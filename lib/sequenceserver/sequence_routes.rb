# frozen_string_literal: true

module SequenceServer
  # Standalone clients may still address local databases directly. Managed
  # requests always use the saved job and ignore caller-supplied databases.
  module SequenceRoutes
    def sequence_response
      ids = params[:sequence_ids].to_s.split(',').uniq
      job_id = params[:job_id]
      return job_sequences(job_id, ids) if Consistency.managed? || job_id

      local_sequences(ids, params[:database_ids].to_s.split(','))
    end

    private

    def job_sequences(job_id, ids)
      job = finished_job(job_id)
      halt 400, { error: 'No sequence ids provided' }.to_json if ids.empty?
      Consistency.store.with_job(job.id) do
        job.raise!
        Consistency.managed? ? matched_sequences(job, ids) : local_sequences(ids, job.databases.map(&:id))
      end
    end

    def finished_job(job_id)
      job = Job.fetch(job_id)
      halt 404, { error: 'Job not found' }.to_json unless job
      halt 409, { error: 'The search is not finished' }.to_json unless job.done?

      job
    end

    def local_sequences(ids, databases)
      halt 422, { error: 'No sequence ids provided' }.to_json if ids.empty?
      halt 422, { error: 'No database ids provided' }.to_json if databases.empty?
      download = request.post?
      results = Sequence::Retriever.new(ids, databases, download, normalize: false)
      return results.to_json unless download

      send_file results.file.path, type: results.mime, filename: results.filename
    end

    def matched_sequences(job, ids)
      records = MatchedFasta.records(job, ids)
      return { error_msgs: [], sequences: records }.to_json unless request.post?

      count = ids.length
      basename = count == 1 ? ids.first.gsub(/[^a-zA-Z0-9_.-]/, '_') : "#{count}_hits"
      content_type :fasta
      attachment "sequenceserver-#{basename}.fa"
      MatchedFasta.fasta(records)
    end
  end
end
