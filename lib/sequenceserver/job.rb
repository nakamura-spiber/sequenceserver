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

module SequenceServer
  # Persistent job metadata uses the shared worker lock/file contract.
  class Job
    ID_SEGMENT = '[a-zA-Z0-9_-][a-zA-Z0-9_.-]*'.freeze
    ID_PATTERN = %r{\A#{ID_SEGMENT}(/#{ID_SEGMENT})*\z}

    class << self
      # Validation happens before locking and creates no job directory.
      # Admission remains held through complete publication and enqueueing.
      def create(params)
        BLAST::Job.validate_params!(params)
        store = Consistency.store
        store.with_admission do
          unless store.admission_open?
            raise Consistency::AdmissionClosed, 'The search environment is not accepting searches. Your search was not submitted.'
          end
          store.database_uses(Database[params[:databases]].map(&:name))
          previous = Thread.current[:sequenceserver_production_creation]
          begin
            Thread.current[:sequenceserver_production_creation] = true
            enqueue(BLAST::Job.new(params))
          ensure
            Thread.current[:sequenceserver_production_creation] = previous
          end
        end
      rescue Consistency::LockTimeout, Consistency::InvalidRecord, Errno::ENOENT, Errno::EACCES
        raise Consistency::AdmissionClosed, 'The search environment is not accepting searches. Your search was not submitted.'
      end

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

        job_file = File.join(DOTDIR, id, 'job.yaml')
        return nil unless File.file?(job_file)

        File.open(job_file, File::RDONLY | File::NOFOLLOW) do |file|
          YAML.safe_load(file.read, permitted_classes: serializable_classes)
        end
      rescue Errno::ENOENT
        nil
      end

      def delete(id)
        Consistency.uuid!(id)
        Consistency.store.with_job(id) do
          FileUtils.rm_r(File.join(DOTDIR, id)) if File.directory?(File.join(DOTDIR, id))
        end
      end

      def all
        Dir["#{DOTDIR}/**/job.yaml"].filter_map do |file|
          relative = File.dirname(file).delete_prefix("#{DOTDIR}/")
          begin
            fetch(relative)
          rescue StandardError
            # An unreadable job remains on disk for explicit recovery.
            nil
          end
        end
      end

      def enqueue(job)
        pool.queue { job.run }
        job
      end

      private

      def pool
        @pool ||= Pool.new(SequenceServer.config[:num_jobs] || 1)
      end
    end

    include FileUtils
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
      final = File.join(DOTDIR, id)
      staging = File.join(DOTDIR, ".staging-#{id}-#{SecureRandom.hex(8)}")
      contexts = Thread.current[:sequenceserver_job_directories] ||= {}
      Consistency.store.with_job(id) do
        raise Errno::EEXIST, 'job already exists' if File.exist?(final) || File.symlink?(final)

        begin
          mkdir_p(DOTDIR)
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
          File.open(DOTDIR, File::RDONLY) { |directory| directory.fsync }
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
      sys(command, path: config[:bin], stdout: stdout, stderr: stderr)
      done!
    rescue CommandFailed => error
      done! error.exitstatus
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
      contexts && contexts[object_id] || File.join(DOTDIR, id)
    end

    # Used by the startup marker, never changes stderr or a finished job.
    def mark_unfinished!
      Consistency.store.with_job(id) do
        persisted = self.class.fetch(id)
        raise Consistency::InvalidRecord, 'missing persisted job' unless persisted

        persisted.done? ? persisted.send(:repair_run_state) : persisted.send(:done!, 1)
      end
      self
    end

    # Explicit startup-only recovery, authorized by the verified restore report.
    # The default marker continues protecting ordinary finished/legacy jobs.
    def recover_initial_snapshot!
      Consistency.store.with_job(id) do
        context = Consistency.store.read_json(
          File.join(dir, Consistency::INITIAL_RECOVERY_FILE), kind: :initial_recovery)
        unless context.fetch('job_id') == id &&
               !File.exist?(File.join(dir, Consistency::COMMITTED_FILE))
          raise Consistency::InvalidRecord, 'invalid initial recovery context'
        end
        persisted = self.class.fetch(id)
        raise Consistency::InvalidRecord, 'missing restored job' unless persisted

        marked_at = Time.iso8601(context.fetch('marked_at'))
        actual_hash = File.open(persisted.send(:yfile), File::RDONLY | File::NOFOLLOW) do |file|
          raise Consistency::InvalidRecord, 'invalid restored job' unless file.stat.file?

          Digest::SHA256.hexdigest(file.read)
        end
        if actual_hash == context.fetch('restored_yaml_sha256')
          persisted.instance_variable_set(:@completed_at, marked_at)
          persisted.instance_variable_set(:@exitstatus, 1)
          persisted.send(:save)
        elsif persisted.exitstatus == 1 && persisted.completed_at == marked_at
          # YAML was replaced before a crash or the previous response was lost.
          persisted.send(:repair_run_state)
        else
          raise Consistency::InvalidRecord, 'restored job changed before recovery'
        end
      end
      self
    end

    private

    def save
      Consistency.store.with_job(id) do
        mkdir_p(File.join(dir, '.blast'), mode: 0o700)
        Consistency.store.atomic_write(yfile, to_yaml)
        Consistency.store.atomic_json(File.join(dir, Consistency::STATE_FILE),
                                     run_state, kind: :state)
      end
    end

    # YAML is the authoritative persisted job outcome. A crash between the two
    # atomic replacements must be repairable without changing that outcome/time.
    def repair_run_state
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
