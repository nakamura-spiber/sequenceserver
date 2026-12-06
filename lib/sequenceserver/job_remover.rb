require 'sequenceserver/job'

module SequenceServer
  # Bucket lifecycle is authoritative. Local age/job_lifetime never determines
  # deletion: only a valid committed marker and its explicit expiry do.
  class JobRemover
    DEFAULT_JOB_LIFETIME = 43_200

    def initialize(_job_lifetime = nil, interval: 60, start_thread: true)
      unless interval.is_a?(Numeric) && interval.finite? && interval.positive?
        raise ArgumentError, 'invalid cleanup interval'
      end

      @interval = interval
      spawn_cleanup if start_thread
    end

    extend Forwardable
    def_delegators SequenceServer, :logger

    def cleanup(now: Time.now)
      deleted = 0
      Job.all.each do |candidate|
        begin
          Consistency.store.with_job(candidate.id, timeout: 0) do
            job = Job.fetch(candidate.id)
            next unless job && job.done?

            marker = Consistency.store.read_json(
              File.join(job.dir, Consistency::COMMITTED_FILE), kind: :committed
            )
            next unless marker['job_id'] == job.id
            expiry = Consistency.timestamp!(marker['expires_at'], nullable: true)
            next unless expiry && expiry <= now

            Job.delete(job.id)
            deleted += 1
          end
        rescue Consistency::Error, SystemCallError, IOError, Psych::Exception
          # Busy, malformed or incomplete metadata is retention, never expiry.
          next
        end
      end
      deleted
    end

    private

    def spawn_cleanup
      @thread = Thread.new do
        loop do
          begin
            count = cleanup
            logger.info("JobRemover: deleted #{count} expired jobs.") if count.positive?
          rescue StandardError
            # Never log YAML/private records or an exception carrying query data.
            logger.warn('JobRemover: cleanup deferred; metadata needs review.')
          end
          sleep @interval
        end
      end
    end
  end
end
