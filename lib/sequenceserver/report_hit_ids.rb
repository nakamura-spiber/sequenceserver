# frozen_string_literal: true

require 'digest'
require 'json'

module SequenceServer
  # A derived index for the interval before the worker publishes its FASTA.
  # Callers hold the job lock and check the release before consulting this file.
  class ReportHitIds
    FILENAME = '.sequenceserver-hit-ids.json'

    def initialize(job)
      @job = job
      @path = File.join(job.dir, FILENAME)
    end

    def fetch
      ids = cached_ids if Consistency.managed?
      return ids if ids

      report = block_given? ? yield : BLAST::Report.new(@job)
      build(report)
    end

    private

    def build(report)
      fail ArtifactAccess::Unavailable unless report.done?

      ids = report.queries.flat_map { |query| query.hits.map(&:id) }.uniq
      write_index(ids) if Consistency.managed?
      ids
    end

    def cached_ids
      record = JSON.parse(Consistency.store.read_job_file(@path))
      return unless record.is_a?(Hash)

      ids = record['ids']
      ids if ids.is_a?(Array) && record['digest'] == digest(ids)
    rescue SystemCallError, IOError, JSON::JSONError, Consistency::InvalidRecord
      nil
    end

    def write_index(ids)
      record = { digest: digest(ids), ids: ids }
      Consistency.store.atomic_write(@path, JSON.generate(record))
    rescue SystemCallError, IOError
      # An unavailable cache must not prevent access to a verified report.
      SequenceServer.logger.warn('Could not cache report hit IDs.')
    end

    # Bind the list to this job and its source files without rereading the
    # XML and TSV. A damaged list or a replaced source invalidates the cache.
    def digest(ids)
      paths = %w[xml custom_tsv].map { |type| BLAST::Formatter.filename(type) }
      sources = (paths << Consistency::SUBMISSION_FILE).map { |path| file_identity(path) }
      Digest::SHA256.hexdigest(JSON.generate([@job.id, sources, ids]))
    end

    def file_identity(path)
      stat = File.lstat(File.join(@job.dir, path))
      [stat.dev, stat.ino, stat.size, stat.mtime.to_r.to_s]
    rescue Errno::ENOENT
      nil
    end
  end
end
