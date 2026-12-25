require 'sequenceserver/job'

module SequenceServer
  # Standalone jobs use the local retention setting. A managed job may only
  # expire when its worker has committed a snapshot and supplied an expiry.
  class JobRemover
    DEFAULT_JOB_LIFETIME = 43_200

    def initialize(job_lifetime = nil, interval: 60, start_thread: true)
      validate_interval(interval)
      @interval = interval
      managed = Consistency.managed?
      @lifetime = local_lifetime(job_lifetime) unless managed
      spawn_cleanup if start_thread && (managed || @lifetime)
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
            next unless job&.done? && expired?(job, now)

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

    def validate_interval(interval)
      return if interval.is_a?(Numeric) && interval.finite? && interval.positive?

      fail ArgumentError, 'invalid cleanup interval'
    end

    def local_lifetime(minutes)
      return if ['Infinity', Float::INFINITY].include?(minutes)

      Integer(minutes || DEFAULT_JOB_LIFETIME) * 60
    end

    def expired?(job, now)
      return @lifetime && job.completed_at && job.completed_at + @lifetime <= now unless Consistency.managed?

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
