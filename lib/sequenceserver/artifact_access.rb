require 'sequenceserver/consistency'

module SequenceServer
  # All checks below run with the job lock held. Ready artifacts never consult
  # the current database or invoke tools; the opened inode survives unlink.
  module ArtifactAccess
    class Unavailable < StandardError
      def initialize(message = 'The saved results for this job are not available. Contact the administrator.')
        super(message)
      end

      def http_status
        409
      end

      def title
        'Saved results unavailable'
      end
    end

    class FileBody
      def initialize(file)
        @file = file
      end

      def each
        while (chunk = @file.read(64 * 1024))
          yield chunk
        end
      ensure
        close
      end

      def close
        @file.close unless @file.closed?
      end
    end

    def self.readiness(job)
      path = File.join(job.dir, Consistency::ARTIFACTS_FILE)
      return nil unless File.exist?(path) || File.symlink?(path)

      record = Consistency.store.read_json(path, kind: :readiness)
      raise Unavailable unless record['job_id'] == job.id

      submission_path = File.join(job.dir, Consistency::SUBMISSION_FILE)
      if File.exist?(submission_path) || File.symlink?(submission_path)
        submission = Consistency.store.read_json(submission_path, kind: :submission)
        releases = submission['databases'].map { |database| database['release_id'] }.uniq.sort
        unless submission['job_id'] == job.id && releases == record['release_ids'].uniq.sort
          raise Unavailable
        end
      end
      record
    rescue Consistency::InvalidRecord, SystemCallError
      raise Unavailable
    end

    def self.open_ready(job, record, type)
      raise Unavailable unless record['job_id'] == job.id && record['artifacts'].key?(type)

      Consistency.store.open_artifact(job.dir, record, type).tap(&:binmode)
    rescue Consistency::InvalidRecord, SystemCallError
      raise Unavailable
    end

    def self.saved_xml_size(job, record)
      Consistency.store.artifact_size(job.dir, record, 'xml')
    rescue Consistency::InvalidRecord, SystemCallError
      raise Unavailable
    end

    def self.ensure_generation!(job)
      return true unless Consistency.managed?

      submission = Consistency.store.read_json(
        File.join(job.dir, Consistency::SUBMISSION_FILE), kind: :submission
      )
      raise Unavailable unless submission['job_id'] == job.id

      session = Consistency.store.session_map
      unless submission['databases'].all? do |database|
        session['databases'][database['database_path']] == database['release_id']
      end
        raise Unavailable
      end
      true
    rescue Consistency::InvalidRecord, SystemCallError
      raise Unavailable
    end
  end
end
