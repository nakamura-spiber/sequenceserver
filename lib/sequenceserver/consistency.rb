# frozen_string_literal: true

require 'json'
require 'digest'
require 'securerandom'
require 'time'
require 'pathname'
require 'fileutils'

module SequenceServer
  # Shared worker file contract. Errors deliberately omit record contents.
  module Consistency
    FILE_CONTRACT_VERSION = 1
    JOB_ROOT = '/var/lib/sequenceserver/'
    ADMISSION_LOCK = '/run/blast/control/admission.lock'
    ADMISSION_FILE = '/run/blast/control/admission'
    WORKER_SESSION_FILE = '/run/blast/control/releases.json'
    JOB_LOCK_ROOT = '/run/blast/locks/jobs/'
    SUBMISSION_FILE = '.blast/submission.json'
    STATE_FILE = '.blast/state.json'
    ARTIFACTS_FILE = '.blast/artifacts.json'
    COMMITTED_FILE = '.blast/committed.json'
    INITIAL_RECOVERY_FILE = '.blast/initial-recovery.json'
    INITIAL_RECOVERY_RESULT_FILE = '.blast/initial-recovery-result.json'
    REQUIRED_REPORTS = %w[json xml std_tsv full_tsv pairwise matched_fasta].freeze
    PROGRAMS = %w[blastp blastx blastn tblastn tblastx].freeze
    MAX_RECORD_BYTES = 1024 * 1024
    UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
    SHA256 = /\A[0-9a-f]{64}\z/
    RELEASE_ID = /\A(?:ncbi:nr:[^\s]+:[0-9a-f]{16}|custom:[a-z0-9_-]+:[a-z0-9_-]+|legacy:poc:[a-z0-9_-]+|fixture:[a-z0-9_-]+:[0-9a-f]{16})\z/

    class Error < StandardError; end
    class InvalidRecord < Error; end
    class AdmissionClosed < Error; end
    class LockTimeout < Error; end
    class LockOrderError < Error; end

    class << self
      attr_writer :store

      def store
        @store ||= Store.standalone(DOTDIR)
      end

      def managed?
        store.managed?
      end

      def valid_uuid?(value)
        value.is_a?(String) && UUID.match?(value)
      end

      def parse_json(bytes)
        raise InvalidRecord, 'record exceeds size limit' if bytes.bytesize > MAX_RECORD_BYTES

        reject_duplicate_keys!(bytes)
        parsed = JSON.parse(bytes, create_additions: false, allow_nan: false, max_nesting: 64)
        plain_json(parsed)
      rescue JSON::ParserError, EncodingError, ArgumentError
        raise InvalidRecord, 'invalid JSON record'
      end

      # JSON backends differ in their object_class hooks. Scan string keys
      # before parsing so duplicate and escaped-equivalent names are rejected
      # consistently by both json_pure and the native stdlib backend.
      def reject_duplicate_keys!(bytes)
        stack = []
        index = 0
        while index < bytes.bytesize
          byte = bytes.getbyte(index)
          if byte == 34
            start = index
            index += 1
            loop do
              raise InvalidRecord, 'invalid JSON record' if index >= bytes.bytesize

              current = bytes.getbyte(index)
              if current == 92
                index += 2
              elsif current == 34
                break
              else
                index += 1
              end
            end
            if stack.last && stack.last[:kind] == :object && stack.last[:key]
              key = JSON.parse(bytes.byteslice(start, index - start + 1),
                               create_additions: false, quirks_mode: true)
              keys = stack.last[:keys]
              raise InvalidRecord, 'duplicate record field' if keys.key?(key)

              keys[key] = true
              stack.last[:key] = false
            end
          elsif byte == 123
            stack << { kind: :object, key: true, keys: {} }
          elsif byte == 91
            stack << { kind: :array }
          elsif byte == 125 || byte == 93
            stack.pop
          elsif byte == 44 && stack.last && stack.last[:kind] == :object
            stack.last[:key] = true
          end
          raise InvalidRecord, 'record nesting bound exceeded' if stack.size > 64

          index += 1
        end
      end

      def plain_json(value)
        case value
        when Hash
          value.each_with_object({}) { |(key, item), result| result[key] = plain_json(item) }
        when Array
          value.map { |item| plain_json(item) }
        when Float
          raise InvalidRecord, 'nonfinite record number' unless value.finite?

          value
        else
          value
        end
      end

      def relative_path!(value)
        unless value.is_a?(String) && !value.empty? &&
               value.split('/', -1).none? { |part| ['', '.', '..'].include?(part) } &&
               !value.match?(/[\\\x00-\x1f\x7f]/)
          raise InvalidRecord, 'invalid relative path'
        end
        value
      end

      def database_path!(value)
        unless value.is_a?(String) && value.start_with?('/') && value != '/'
          raise InvalidRecord, 'invalid database path'
        end
        relative_path!(value.delete_prefix('/'))
        value
      end

      def shape!(record, names, version: 1)
        unless record.is_a?(Hash) && record.keys.sort == names.sort &&
               record['schema_version'].is_a?(Integer) && record['schema_version'] == version
          raise InvalidRecord, 'unsupported record shape'
        end
      end

      def uuid!(value)
        raise InvalidRecord, 'invalid record identity' unless valid_uuid?(value)

        value
      end

      def release!(value)
        unless value.is_a?(String) && RELEASE_ID.match?(value)
          raise InvalidRecord, 'invalid release identity'
        end
        value
      end

      def sha!(value)
        unless value.is_a?(String) && SHA256.match?(value)
          raise InvalidRecord, 'invalid digest'
        end
        value
      end

      def timestamp!(value, nullable: false)
        return nil if nullable && value.nil?

        unless value.is_a?(String) &&
               value.match?(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})\z/)
          raise InvalidRecord, 'invalid timestamp'
        end
        Date.iso8601(value[0, 10])
        parts = value[11, 8].split(':').map(&:to_i)
        zone = value.end_with?('Z') ? [0, 0] : value[-5, 5].split(':').map(&:to_i)
        unless parts[0] < 24 && parts[1] < 60 && parts[2] < 60 && zone[0] < 24 && zone[1] < 60
          raise InvalidRecord, 'invalid timestamp'
        end
        Time.iso8601(value)
      rescue ArgumentError
        raise InvalidRecord, 'invalid timestamp'
      end

      def validate_session_map(record)
        shape!(record, %w[schema_version provenance_id databases])
        uuid!(record['provenance_id'])
        databases = record['databases']
        unless databases.is_a?(Hash) && !databases.empty?
          raise InvalidRecord, 'empty database map'
        end
        databases.each do |path, release|
          database_path!(path)
          release!(release)
        end
        record
      end

      def validate_submission(record)
        shape!(record, %w[schema_version job_id submitted_at program databases origin query_sha256 parameters],
               version: 2)
        uuid!(record['job_id'])
        timestamp!(record['submitted_at'], nullable: true)
        sha!(record['query_sha256'])
        unless PROGRAMS.include?(record['program']) &&
               %w[production poc-import].include?(record['origin']) &&
               record['parameters'].is_a?(Array) &&
               record['parameters'].all? { |item| item.is_a?(String) }
          raise InvalidRecord, 'invalid submission metadata'
        end
        uses = record['databases']
        unless uses.is_a?(Array) && !uses.empty?
          raise InvalidRecord, 'empty database selection'
        end
        paths = uses.map do |use|
          shape!(use, %w[schema_version database_path release_id provenance_id])
          database_path!(use['database_path'])
          release!(use['release_id'])
          if record['origin'] == 'production'
            uuid!(use['provenance_id'])
            raise InvalidRecord, 'invalid production provenance' if use['release_id'].start_with?('legacy:')
          elsif !use['provenance_id'].nil? || !use['release_id'].start_with?('legacy:')
            raise InvalidRecord, 'invalid legacy provenance'
          end
          use['database_path']
        end
        raise InvalidRecord, 'duplicate database path' unless paths.uniq.size == paths.size

        record
      end

      def validate_state(record)
        shape!(record, %w[schema_version job_id state submitted_at started_at finished_at exit_status])
        uuid!(record['job_id'])
        unless %w[queued running finished].include?(record['state'])
          raise InvalidRecord, 'invalid job state'
        end
        %w[submitted_at started_at finished_at].each { |key| timestamp!(record[key], nullable: true) }
        status = record['exit_status']
        unless status.nil? || status.is_a?(Integer)
          raise InvalidRecord, 'invalid exit status'
        end
        if record['state'] == 'finished'
          if record['finished_at'].nil? || status.nil?
            raise InvalidRecord, 'finished job lacks outcome'
          end
        elsif !record['finished_at'].nil? || !status.nil?
          raise InvalidRecord, 'unfinished job has outcome'
        end
        record
      end

      def validate_readiness(record)
        shape!(record, %w[schema_version job_id ready_at artifacts release_ids], version: 2)
        uuid!(record['job_id'])
        timestamp!(record['ready_at'])
        releases = record['release_ids']
        unless releases.is_a?(Array) && !releases.empty?
          raise InvalidRecord, 'empty artifact releases'
        end
        releases.each { |release| release!(release) }
        artifacts = record['artifacts']
        unless artifacts.is_a?(Hash) && artifacts.keys.sort == REQUIRED_REPORTS.sort
          raise InvalidRecord, 'incomplete artifacts'
        end
        paths = artifacts.values.map do |artifact|
          shape!(artifact, %w[schema_version path sha256])
          relative_path!(artifact['path'])
          sha!(artifact['sha256'])
          artifact['path']
        end
        raise InvalidRecord, 'duplicate artifact path' unless paths.uniq.size == paths.size

        record
      end

      def validate_committed(record)
        shape!(record, %w[schema_version job_id snapshot_id snapshot expiry_exception expires_at])
        uuid!(record['job_id'])
        uuid!(record['snapshot_id'])
        snapshot = record['snapshot']
        shape!(snapshot, %w[schema_version name generation sha256 size])
        relative_path!(snapshot['name'])
        sha!(snapshot['sha256'])
        unless snapshot['generation'].is_a?(Integer) && snapshot['generation'].positive? &&
               snapshot['size'].is_a?(Integer) && snapshot['size'] >= 0 &&
               snapshot['name'] == "jobs/#{record['job_id']}/snapshots/#{record['snapshot_id']}/snapshot.json"
          raise InvalidRecord, 'invalid committed snapshot'
        end
        exception = record['expiry_exception']
        unless exception.nil?
          shape!(exception, %w[schema_version until reason decided_by decision_reference])
          timestamp!(exception['until'], nullable: true)
          unless exception['reason'] == 'D7' && exception['decided_by'].is_a?(String) &&
                 exception['decision_reference'].is_a?(String)
            raise InvalidRecord, 'invalid expiry exception'
          end
        end
        expiry = timestamp!(record['expires_at'], nullable: true)
        indefinite = !exception.nil? && exception['until'].nil?
        unless expiry.nil? == indefinite
          raise InvalidRecord, 'invalid null expiry'
        end
        if exception && exception['until'] && expiry < timestamp!(exception['until'])
          raise InvalidRecord, 'expiry precedes exception'
        end
        record
      end

      def validate_initial_recovery(record)
        shape!(record, %w[schema_version job_id snapshot restored_yaml_sha256 marked_at])
        uuid!(record['job_id'])
        sha!(record['restored_yaml_sha256'])
        timestamp!(record['marked_at'])
        snapshot = record['snapshot']
        shape!(snapshot, %w[schema_version name generation sha256 size])
        sha!(snapshot['sha256'])
        prefix = "jobs/#{record['job_id']}/snapshots/"
        unless snapshot['name'].is_a?(String) && snapshot['name'].start_with?(prefix)
          raise InvalidRecord, 'invalid recovery source'
        end
        tail = snapshot['name'].delete_prefix(prefix).split('/', -1)
        unless tail.size == 2 && tail[1] == 'snapshot.json'
          raise InvalidRecord, 'invalid recovery source'
        end
        uuid!(tail[0])
        unless snapshot['generation'].is_a?(Integer) && snapshot['generation'].positive? &&
               snapshot['size'].is_a?(Integer) && snapshot['size'] >= 0
          raise InvalidRecord, 'invalid recovery source'
        end
        record
      end

      def validate_initial_recovery_result(record)
        shape!(record, %w[schema_version recovery marked_yaml_sha256])
        validate_initial_recovery(record['recovery'])
        sha!(record['marked_yaml_sha256'])
        record
      end

      def validate(record, kind)
        case kind.to_sym
        when :session_map then validate_session_map(record)
        when :submission then validate_submission(record)
        when :state then validate_state(record)
        when :readiness then validate_readiness(record)
        when :committed then validate_committed(record)
        when :initial_recovery then validate_initial_recovery(record)
        when :initial_recovery_result then validate_initial_recovery_result(record)
        else raise InvalidRecord, 'unknown record kind'
        end
      end
    end

    # The paths are trusted process configuration, never request parameters.
    class Store
      attr_reader :control_root, :lock_root, :job_root

      def self.standalone(root)
        new(control_root: nil, lock_root: File.join(root, '.locks'), job_root: root)
      end

      def initialize(control_root: '/run/blast/control', lock_root: '/run/blast/locks/jobs', job_root: nil)
        job_root ||= DOTDIR if defined?(DOTDIR)
        if job_root
          @configured_root = absolute_root!(job_root)
          # The user's home or job root may be a link. Pin it once, before
          # creating locks or jobs. A first launch may need to create the root.
          @job_root = resolve_job_root(@configured_root)
        end
        @control_root = absolute_root!(control_root) unless control_root.nil?
        @lock_root = job_path(absolute_root!(lock_root))
      end

      def managed?
        !control_root.nil?
      end

      # Existing reports may still be served during a worker outage.
      def check_worker_files(logger)
        controls = %w[admission.lock admission releases.json]
        return if File.directory?(lock_root) && File.writable?(lock_root) &&
                  controls.all? { |file| File.readable?(File.join(control_root, file)) }

        logger.warn('Managed job control files or locks are unavailable. Check the worker before submitting searches.')
      end

      def with_admission(timeout: 10, &block)
        lock(File.join(control_root, 'admission.lock'), timeout, &block)
      end

      def with_job(job_id, timeout: 30, &block)
        FileUtils.mkdir_p(lock_root, mode: 0o700) unless managed?
        lock(job_lock_path(job_id), timeout, job_id: job_id, &block)
      end

      def admission_open?
        read_regular(File.join(control_root, 'admission'), limit: 16) == 'open'
      rescue Error, SystemCallError, IOError
        false
      end

      def session_map
        read_json(File.join(control_root, 'releases.json'), kind: :session_map)
      end

      def database_uses(paths)
        session = session_map
        unless paths.is_a?(Array) && !paths.empty? && paths.uniq.size == paths.size
          raise InvalidRecord, 'invalid database selection'
        end
        paths.map do |path|
          Consistency.database_path!(path)
          release = session['databases'][path]
          raise InvalidRecord, 'database unavailable' unless release

          {
            'schema_version' => 1, 'database_path' => path,
            'release_id' => release, 'provenance_id' => session['provenance_id']
          }
        end
      end

      def validate_submission(record)
        Consistency.validate_submission(record)
      end

      def validate_state(record)
        Consistency.validate_state(record)
      end

      def validate_readiness(record)
        Consistency.validate_readiness(record)
      end

      def validate_committed(record)
        Consistency.validate_committed(record)
      end

      def read_json(path, kind:)
        Consistency.validate(Consistency.parse_json(read_regular(path)), kind)
      end

      # Job YAML and derived report data can exceed the metadata size limit.
      def read_job_file(path)
        open_regular(path, &:read)
      end

      def atomic_json(path, record, kind:)
        Consistency.validate(record, kind)
        atomic_write(path, JSON.generate(record))
      end

      # Publish complete bytes without overwriting an immutable record. A hard
      # link gives exclusive-create semantics without exposing partial JSON.
      def create_json(path, record, kind:)
        Consistency.validate(record, kind)
        write_complete(path, JSON.generate(record), exclusive: true)
      end

      def atomic_write(path, bytes)
        write_complete(path, bytes, exclusive: false)
      end

      def holding_job?(job_id)
        state[:held].any? { |item| item[:kind] == :job && item[:path] == job_lock_path(job_id) }
      end

      # A warning needs only the size. Do not read a potentially huge file
      # just to decide whether to offer the user a download.
      def artifact_size(job_dir, readiness, type)
        stat = File.lstat(locked_artifact_path(job_dir, readiness, type))
        fail InvalidRecord, 'artifact is not a regular file' unless stat.file?

        stat.size
      end

      # Call while holding the job lock; return the verified open descriptor so
      # streaming can continue after unlock and even after an unlink.
      def open_artifact(job_dir, readiness, type)
        path = locked_artifact_path(job_dir, readiness, type)
        file = File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK)
        begin
          raise InvalidRecord, 'artifact is not a regular file' unless file.stat.file?

          digest = Digest::SHA256.new
          buffer = ''.b
          digest.update(buffer) while file.read(64 * 1024, buffer)
          expected = readiness['artifacts'][type]['sha256']
          fail InvalidRecord, 'artifact checksum mismatch' unless digest.hexdigest == expected

          file.rewind
          file
        rescue Exception
          file.close
          raise
        end
      end

      private

      def locked_artifact_path(job_dir, readiness, type)
        Consistency.validate_readiness(readiness)
        id = File.basename(File.expand_path(job_dir))
        unless id == readiness['job_id'] && holding_job?(id)
          fail InvalidRecord, 'artifact job identity or lock mismatch'
        end

        entry = readiness['artifacts'][type]
        fail InvalidRecord, 'artifact unavailable' unless entry

        safe_artifact_path(job_dir, entry['path'])
      end

      # Standalone XML imports may have legacy, multi-segment identifiers.
      def job_lock_path(job_id)
        name = managed? ? Consistency.uuid!(job_id) : Digest::SHA256.hexdigest(job_id)
        File.join(lock_root, "#{name}.lock")
      end

      def absolute_root!(path)
        unless path.is_a?(String) && path.start_with?('/') && !path.include?("\0")
          raise InvalidRecord, 'invalid configured directory'
        end
        File.expand_path(path)
      end

      def resolve_job_root(path)
        File.realpath(path)
      rescue Errno::ENOENT
        raise if File.symlink?(path)

        File.join(resolve_job_root(File.dirname(path)), File.basename(path))
      end

      # Translate only the exact configured prefix. Never resolve links in
      # job-controlled components, including .locks and .blast.
      def job_path(path)
        return path unless @configured_root && path.start_with?("#{@configured_root}/")

        File.join(job_root, path.delete_prefix("#{@configured_root}/"))
      end

      def state
        current = Thread.current[:sequenceserver_consistency_locks]
        unless current && current[:pid] == Process.pid
          current = { pid: Process.pid, held: [] }
          Thread.current[:sequenceserver_consistency_locks] = current
        end
        current
      end

      def lock(path, timeout, job_id: nil)
        validate_timeout!(timeout)
        held = state[:held]
        # Same-thread nested saves and deletions share the outer descriptor.
        return yield if held.any? { |item| item[:path] == path }

        kind = lock_kind(job_id)
        with_current_lock(path, kind, timeout) do |file|
          item = { path: path, kind: kind }
          held << item
          begin
            yield
          ensure
            held.delete(item)
            retire_unused_lock(file, job_id) if job_id && !managed?
          end
        end
      end

      def validate_timeout!(timeout)
        return if timeout.is_a?(Numeric) && timeout.finite? && timeout >= 0

        fail ArgumentError, 'invalid lock timeout'
      end

      def lock_kind(job_id)
        return :job if job_id
        return :admission unless state[:held].any? { |item| item[:kind] == :job }

        fail LockOrderError, 'admission lock must precede job lock'
      end

      # A waiter may have opened a lock just before the previous holder
      # unlinked it. Retry on the current inode within the original deadline.
      def with_current_lock(path, kind, timeout)
        flags = kind == :job ? File::RDWR | File::CREAT : File::RDONLY
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        file = loop do
          candidate = open_current_lock(path, flags, deadline)
          break candidate if candidate

          remaining_time!(deadline)
        end
        yield file
      ensure
        file&.flock(File::LOCK_UN)
        file&.close
      end

      def open_current_lock(path, flags, deadline)
        file = File.open(safe_parent!(path), flags | File::NOFOLLOW | File::NONBLOCK, 0o600)
        fail InvalidRecord, 'lock is not a regular file' unless file.stat.file?

        sleep([0.01, remaining_time!(deadline)].min) until file.flock(File::LOCK_EX | File::LOCK_NB)
        current = current_lock?(file)
        file if current
      ensure
        file&.close unless current
      end

      def remaining_time!(deadline)
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        fail LockTimeout, 'lock acquisition timed out' if remaining <= 0

        remaining
      end

      def current_lock?(file)
        entry = File.lstat(file.path)
        opened = file.stat
        entry.dev == opened.dev && entry.ino == opened.ino
      rescue Errno::ENOENT
        false
      end

      # Unlink only while holding the outermost lock. This also retires a
      # fresh lock opened by a waiting request after the job was deleted.
      def retire_unused_lock(file, job_id)
        return if File.exist?(File.join(job_root, job_id))

        File.unlink(file.path) if current_lock?(file)
      end

      def safe_parent!(path)
        expanded = job_path(File.expand_path(path))
        Pathname.new(File.dirname(expanded)).ascend do |ancestor|
          stat = File.lstat(ancestor.to_s)
          raise InvalidRecord, 'unsafe parent directory' unless stat.directory? && !stat.symlink?

          break if ancestor.to_s == job_root
        end
        expanded
      end

      def open_regular(path)
        path = safe_parent!(path)
        File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
          fail InvalidRecord, 'record is not a regular file' unless file.stat.file?

          yield file
        end
      end

      def read_regular(path, limit: MAX_RECORD_BYTES)
        open_regular(path) do |file|
          bytes = file.read(limit + 1) || ''.b
          raise InvalidRecord, 'record exceeds size limit' if bytes.bytesize > limit

          bytes
        end
      rescue JSON::ParserError, EncodingError
        raise InvalidRecord, 'invalid record'
      end

      def write_complete(path, bytes, exclusive:)
        unless bytes.is_a?(String)
          raise InvalidRecord, 'invalid file bytes'
        end
        expanded = safe_parent!(path)
        temp = File.join(File.dirname(expanded), ".#{File.basename(expanded)}.#{SecureRandom.hex(12)}.tmp")
        begin
          File.open(temp, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |file|
            file.write(bytes)
            file.flush
            file.fsync
          end
          if exclusive
            File.link(temp, expanded)
          else
            File.rename(temp, expanded)
          end
          File.open(File.dirname(expanded), File::RDONLY) { |directory| directory.fsync }
          expanded
        ensure
          File.unlink(temp) if File.exist?(temp)
        end
      end

      def safe_artifact_path(job_dir, relative)
        Consistency.relative_path!(relative)
        root = job_path(File.expand_path(job_dir))
        path = safe_parent!(File.join(root, relative))
        parent = File.realpath(File.dirname(path))
        fail InvalidRecord, 'artifact escaped job' unless parent == root || parent.start_with?("#{root}/")

        path
      end
    end
  end
end
