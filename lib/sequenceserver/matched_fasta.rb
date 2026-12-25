# frozen_string_literal: true

require 'sequenceserver/artifact_access'
require 'sequenceserver/sequence'

module SequenceServer
  # A complete artifact is published only by the full download path. Individual
  # requests resolve only the requested report hits against the original release.
  module MatchedFasta
    def self.records(job, requested)
      file = saved_file(job)
      return select(file, requested) if file

      ids = requested.uniq
      fail ArtifactAccess::Unavailable unless (ids - report_ids(job)).empty?

      retrieve(job, ids).map(&:info)
    end

    def self.open(job)
      file = saved_file(job)
      return file if file

      ids = report_ids(job)
      bytes = retrieve(job, ids).map { |sequence| "#{sequence.fasta}\n" }.join
      Consistency.store.atomic_write(cache_path(job), bytes)
      open_cache(job)
    end

    def self.saved_file(job)
      record = ArtifactAccess.readiness(job)
      return ArtifactAccess.open_ready(job, record, 'matched_fasta') if record

      ArtifactAccess.ensure_generation!(job)
      open_cache(job) if File.exist?(cache_path(job))
    end

    def self.cache_path(job)
      File.join(job.dir, 'sequenceserver-matched_fasta_report.fa')
    end

    def self.open_cache(job)
      File.open(cache_path(job), File::RDONLY | File::NOFOLLOW).tap(&:binmode)
    end

    def self.report_ids(job)
      report = BLAST::Report.new(job)
      fail ArtifactAccess::Unavailable unless report.done?

      report.queries.flat_map { |query| query.hits.map(&:id) }.uniq
    end

    def self.retrieve(job, ids)
      return [] if ids.empty?

      Sequence::Retriever.new(ids, job.databases.map(&:id)).sequences
    rescue InvalidSequenceIdError, InputError, CommandFailed
      raise ArtifactAccess::Unavailable, 'One or more hits are missing or ambiguous. Try selecting individual hits.'
    end
    private_class_method :saved_file, :cache_path, :open_cache, :report_ids, :retrieve

    # A saved FASTA is the only input for a ready job, even if current DBs differ.
    def self.select(file, requested)
      # Hash insertion order preserves the requested order. Only retain bytes
      # for requested IDs, even when the saved file has a different order.
      records = requested.to_h { |id| [id, nil] }
      read_records(file, records)
      fail ArtifactAccess::Unavailable if records.value?(nil)

      records.values
    ensure
      file.close
    end

    def self.read_records(file, records)
      id = nil
      file.each_line do |line|
        line.force_encoding(Encoding::UTF_8)
        fail ArtifactAccess::Unavailable unless line.valid_encoding?

        if line.start_with?('>')
          id = read_header(line, records)
        elsif id
          records.dig(id, :value)&.concat(line.strip)
        elsif !line.strip.empty?
          fail ArtifactAccess::Unavailable
        end
      end
    end

    def self.read_header(line, records)
      id, title = line[1..].strip.split(/\s+/, 2)
      fail ArtifactAccess::Unavailable if !id || records[id]

      records[id] = { id: id, title: title, value: +'' } if records.key?(id)
      id
    end
    private_class_method :read_header, :read_records

    def self.fasta(records)
      records.map do |record|
        header = ">#{record.fetch(:id)} #{record[:title]}"
        lines = [header, *record.fetch(:value).scan(/.{1,60}/), '']
        lines.join("\n")
      end.join
    end
  end
end
