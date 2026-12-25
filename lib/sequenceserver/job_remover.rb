require 'sequenceserver/job'

module SequenceServer
  # Standalone jobs use the local retention setting. A managed job may only
  # expire when its worker has committed a snapshot and supplied an expiry.
  class JobRemover
    DEFAULT_JOB_LIFETIME = 43_200

    def initialize(job_lifetime = nil, interval: 60, start_thread: true)
      unless interval.is_a?(Numeric) && interval.finite? && interval.positive?
        raise ArgumentError, 'invalid cleanup interval'
      end

      @interval = interval
      unless Consistency.managed?
        return if ['Infinity', Float::INFINITY].include?(job_lifetime)

        @lifetime = Integer(job_lifetime || DEFAULT_JOB_LIFETIME) * 60
      end
      spawn_cleanup if start_thread
    end

    extend Forwardable
    def_delegators SequenceServer, :logger

    def cleanup(now: Time.now)
      deleted = 0
      Job.all.each do |candidate|
        next unless Consistency.valid_uuid?(candidate.id)

        begin
          Consistency.store.with_job(candidate.id, timeout: 0) do
            job = Job.fetch(candidate.id)
            next unless job && job.done?
            next unless expired?(job, now)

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

    def expired?(job, now)
      unless Consistency.managed?
        return @lifetime && job.completed_at && job.completed_at + @lifetime <= now
      end

      marker = Consistency.store.read_json(File.join(job.dir, Consistency::COMMITTED_FILE), kind: :committed)
      return false unless marker['job_id'] == job.id

      expiry = Consistency.timestamp!(marker['expires_at'], nullable: true)
      expiry && expiry <= now
    end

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
