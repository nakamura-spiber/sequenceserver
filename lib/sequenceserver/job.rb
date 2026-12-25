require 'yaml'
require 'English'
require 'fileutils'
require 'digest/md5'
require 'forwardable'
require 'securerandom'
require 'time'

require 'sequenceserver/pool'
require 'sequenceserver/api_errors'
require 'sequenceserver/consistency'
require 'sequenceserver/initial_recovery'

module SequenceServer
  # Persistent job metadata uses the shared worker lock/file contract.
  class Job
    ID_SEGMENT = '[a-zA-Z0-9_-][a-zA-Z0-9_.-]*'.freeze
    ID_PATTERN = %r{\A#{ID_SEGMENT}(/#{ID_SEGMENT})*\z}

    class << self
      def root
        Consistency.store.job_root
      end

      # Validation happens before locking and creates no job directory.
      # Admission remains held through complete publication and enqueueing.
      def create(params)
        return enqueue(BLAST::Job.new(params)) unless Consistency.managed?

        create_managed(params)
      end

      def create_managed(params)
        BLAST::Job.validate_params!(params)
        store = Consistency.store
        store.with_admission do
          unless store.admission_open?
            raise Consistency::AdmissionClosed, 'The search environment is not accepting searches. Your search was not submitted.'
          end
          store.database_uses(Database[params[:databases]].map(&:name))
          with_production_creation { enqueue(BLAST::Job.new(params)) }
        end
      rescue Consistency::LockTimeout, Consistency::InvalidRecord, Errno::ENOENT, Errno::EACCES
        raise Consistency::AdmissionClosed, 'The search environment is not accepting searches. Your search was not submitted.'
      end
      private :create_managed

      def production_creation?
        Thread.current[:sequenceserver_production_creation] == true
      end

      def serializable_classes
        [
          Time,
          Symbol,
          SequenceServer::Job,
          SequenceServer::BLAST::Job,
          SequenceServer::Database
        ]
      end

      # Atomic metadata replacement means readers see a complete old or new
      # record. Callers modifying a fetched job must take its job lock.
      def fetch(id)
        return nil unless id.to_s.match?(ID_PATTERN)

        job_file = File.join(root, id, 'job.yaml')
        return nil unless File.file?(job_file)
        return if !Consistency.managed? && managed_directory?(id)

        bytes = Consistency.store.read_job_file(job_file)
        job = YAML.safe_load(bytes, permitted_classes: serializable_classes)
        return unless job.is_a?(Job) && job.id == id

        # Recovery must verify the same bytes we deserialized under the lock.
        yield bytes if block_given?
        job
      rescue Errno::ENOENT, Errno::ELOOP, Consistency::InvalidRecord
        nil
      end

      def delete(id)
        Consistency.uuid!(id)
        Consistency.store.with_job(id) do
          return if !Consistency.managed? && managed_directory?(id)

          path = File.join(root, id)
          FileUtils.rm_r(path) if File.directory?(path)
        end
      end

      def all
        Dir.glob('**/job.yaml', base: root).filter_map do |file|
          relative = File.dirname(file)
          begin
            fetch(relative)
          rescue StandardError
            # An unreadable job remains on disk for explicit recovery.
            nil
          end
        end
      end

      def enqueue(job)
        pool.queue do
          # Keep the tool outcome local to this attempt. The in-memory job
          # may already look finished even if publishing its YAML failed.
          tool_status = nil
          job.run { |status| tool_status = status }
        rescue StandardError
          recover_worker_failure(job, tool_status)
        end
        job
      end

      private

      def with_production_creation
        thread = Thread.current
        previous = thread[:sequenceserver_production_creation]
        thread[:sequenceserver_production_creation] = true
        yield
      ensure
        thread[:sequenceserver_production_creation] = previous
      end

      # Give the lock holder a full recovery window to finish. Re-read the
      # durable outcome in case only the final state.json write failed.
      def recover_worker_failure(job, tool_status)
        job.mark_unfinished!(status: tool_status || 1)
        SequenceServer.logger.warn('A job raised an exception. Its saved outcome has been reconciled.')
      rescue StandardError
        SequenceServer.logger.warn('A job could not be updated and needs recovery.')
      end

      # Never apply standalone retention or sharing to a worker snapshot.
      def managed_directory?(id)
        path = File.join(root, id, '.blast')
        File.exist?(path) || File.symlink?(path)
      end

      def pool
        @pool ||= Pool.new(SequenceServer.config[:num_jobs] || 1)
      end
    end

    include FileUtils
    include InitialRecovery
    extend Forwardable
    def_delegators SequenceServer, :config, :logger, :sys

    # Hidden staging is outside Job.all and HTTP addressing. No canonical
    # production folder is published before its immutable submission exists.
    # Staging paths live only in thread-local context, never serialized YAML.
    def initialize(params = {})
      @id = params.fetch(:id, SecureRandom.uuid)
      raise ArgumentError, 'Invalid job id' unless Consistency.valid_uuid?(@id)

      @submitted_at = Time.now
      production = self.class.production_creation?
      root = self.class.root
      final = File.join(root, id)
      staging = File.join(root, ".staging-#{id}-#{SecureRandom.hex(8)}")
      contexts = Thread.current[:sequenceserver_job_directories] ||= {}
      Consistency.store.with_job(id) do
        raise Errno::EEXIST, 'job already exists' if File.exist?(final) || File.symlink?(final)

        begin
          mkdir_p(root)
          Dir.mkdir(staging, 0o700)
          contexts[object_id] = staging
          yield if block_given?
          if production
            record = production_submission
            unless record['job_id'] == id
              raise Consistency::InvalidRecord, 'submission job identity mismatch'
            end
            mkdir_p(File.join(staging, '.blast'), mode: 0o700)
            Consistency.store.create_json(File.join(staging, Consistency::SUBMISSION_FILE),
                                          record, kind: :submission)
          end
          if defined?(@qfile) && @qfile.is_a?(String) && @qfile.start_with?("#{staging}/")
            @qfile = final + @qfile.delete_prefix(staging)
          end
          save
          File.rename(staging, final)
          File.open(root, File::RDONLY, &:fsync)
        rescue Errno::ENOSPC
          raise SystemError, 'Not enough disk space to start a new job'
        rescue Errno::EACCES
          raise SystemError, 'Permission denied to write job data'
        ensure
          contexts.delete(object_id)
          rm_rf(staging) if File.directory?(staging)
        end
      end
    end

    attr_reader :id, :submitted_at, :started_at, :completed_at, :exitstatus

    def command
      fail 'Not implemented.'
    end

    def run
      Consistency.store.with_job(id) do
        @started_at = Time.now
        save
      end
      status = run_command
      yield status if block_given?
      done!(status)
    end

    def done?
      @exitstatus.is_a?(Integer)
    end

    def raise!
      fail if done? && exitstatus != 0
    end

    def stdout
      File.join(dir, 'stdout')
    end

    def stderr
      File.join(dir, 'stderr')
    end

    def dir
      contexts = Thread.current[:sequenceserver_job_directories]
      contexts && contexts[object_id] || File.join(self.class.root, id)
    end

    # At startup an interrupted job defaults to failure. A live worker can
    # supply the actual exit status, but a durable outcome always takes priority.
    def mark_unfinished!(timeout: 30, status: 1)
      Consistency.store.with_job(id, timeout: timeout) do
        persisted = self.class.fetch(id)
        raise Consistency::InvalidRecord, 'missing persisted job' unless persisted

        persisted.done? ? persisted.send(:repair_run_state) : persisted.send(:done!, status)
      end
      self
    end

    private

    def run_command
      sys(command, path: config[:bin], stdout: stdout, stderr: stderr)
      0
    rescue CommandFailed => e
      e.exitstatus
    end

    def save
      Consistency.store.with_job(id) do
        return Consistency.store.atomic_write(yfile, to_yaml) unless Consistency.managed?

        mkdir_p(File.join(dir, '.blast'), mode: 0o700)
        yaml = to_yaml
        yield yaml if block_given?
        Consistency.store.atomic_write(yfile, yaml)
        Consistency.store.atomic_json(File.join(dir, Consistency::STATE_FILE),
                                     run_state, kind: :state)
      end
    end

    # YAML is the authoritative persisted job outcome. A crash between the two
    # atomic replacements must be repairable without changing that outcome/time.
    def repair_run_state
      return unless Consistency.managed?

      path = File.join(dir, Consistency::STATE_FILE)
      persisted = self.class.fetch(id)
      unless persisted && persisted.done? == done? &&
             persisted.exitstatus == exitstatus && persisted.completed_at == completed_at
        raise Consistency::InvalidRecord, 'job outcome was not durably saved; reload before retry'
      end
      expected = persisted.send(:run_state)
      current = begin
        Consistency.store.read_json(path, kind: :state)
      rescue Consistency::InvalidRecord, Errno::ENOENT
        nil
      end
      unless current == expected
        mkdir_p(File.dirname(path), mode: 0o700)
        Consistency.store.atomic_json(path, expected, kind: :state)
      end
    end

    def run_state
      {
        'schema_version' => 1, 'job_id' => id,
        'state' => done? ? 'finished' : started_at ? 'running' : 'queued',
        'submitted_at' => submitted_at && submitted_at.utc.iso8601(9),
        'started_at' => started_at && started_at.utc.iso8601(9),
        'finished_at' => completed_at && completed_at.utc.iso8601(9),
        'exit_status' => exitstatus
      }
    end

    def store(key, value)
      Consistency.relative_path!(key)
      filename = File.join(dir, key)
      Consistency.store.atomic_write(filename, value)
      filename
    end

    def fetch(key)
      Consistency.relative_path!(key)
      filename = File.join(dir, key)
      fail unless File.exist?(filename)

      filename
    end

    def done!(status = 0)
      Consistency.store.with_job(id) do
        if done?
          repair_run_state
          return self
        end

        @completed_at = Time.now
        @exitstatus = status
        save
      end
      self
    end

    def yfile
      File.join(dir, 'job.yaml')
    end
  end
end
