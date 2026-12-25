require 'sequenceserver'
require 'sequenceserver/job'

module SequenceServer
  # Ruby half of startup recovery. The Python owner writes any stderr marker
  # before this tool is called; this tool only updates locked job metadata.
  module MarkUnfinished
    def self.run(ids, stderr: $stderr)
      initial = ids.first == '--initial-snapshots'
      ids = ids.drop(1) if initial
      if ids.empty?
        stderr.puts('At least one job id is required.')
        return 1
      end

      success = true
      ids.each do |id|
        begin
          Consistency.uuid!(id)
          Consistency.store.with_job(id, timeout: 60) do
            job = Job.fetch(id)
            fail Consistency::InvalidRecord, 'job unavailable' unless job&.id == id

            initial ? job.recover_initial_snapshot! : job.mark_unfinished!
          end
        rescue StandardError
          stderr.puts('Unable to mark an unfinished job; metadata or lock needs review.')
          success = false
        end
      end
      success ? 0 : 1
    end
  end
end
