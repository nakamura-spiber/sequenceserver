# frozen_string_literal: true

module SequenceServer
  # Only the explicit --initial-snapshots mode may replace a restored outcome.
  module InitialRecovery
    def recover_initial_snapshot!
      Consistency.store.with_job(id) do
        context = initial_recovery_context
        digest = nil
        persisted = self.class.fetch(id) { |bytes| digest = Digest::SHA256.hexdigest(bytes) }
        fail Consistency::InvalidRecord, 'missing restored job' unless persisted

        persisted.send(:apply_initial_recovery, context, digest)
      end
      self
    end

    private

    def initial_recovery_context
      path = File.join(dir, Consistency::INITIAL_RECOVERY_FILE)
      context = Consistency.store.read_json(path, kind: :initial_recovery)
      committed = File.join(dir, Consistency::COMMITTED_FILE)
      if context.fetch('job_id') != id || File.exist?(committed) || File.symlink?(committed)
        fail Consistency::InvalidRecord, 'invalid initial recovery context'
      end

      context
    end

    def apply_initial_recovery(context, digest)
      if digest == context.fetch('restored_yaml_sha256')
        @completed_at = Time.iso8601(context.fetch('marked_at'))
        @exitstatus = 1
        save { |yaml| record_initial_recovery(context, yaml) }
      elsif matches_initial_recovery?(context, digest)
        repair_run_state
      else
        fail Consistency::InvalidRecord, 'restored job changed before recovery'
      end
    end

    # Write the expected digest before the YAML rename. An earlier interruption
    # leaves the original snapshot eligible for the same write.
    def record_initial_recovery(context, yaml)
      result = {
        'schema_version' => 1, 'recovery' => context,
        'marked_yaml_sha256' => Digest::SHA256.hexdigest(yaml)
      }
      Consistency.store.atomic_json(recovery_result_path, result, kind: :initial_recovery_result)
    end

    def matches_initial_recovery?(context, digest)
      result = Consistency.store.read_json(recovery_result_path, kind: :initial_recovery_result)
      result['recovery'] == context && result['marked_yaml_sha256'] == digest &&
        exitstatus == 1 && completed_at == Time.iso8601(context.fetch('marked_at'))
    rescue Errno::ENOENT
      false
    end

    def recovery_result_path
      File.join(dir, Consistency::INITIAL_RECOVERY_RESULT_FILE)
    end
  end
end
