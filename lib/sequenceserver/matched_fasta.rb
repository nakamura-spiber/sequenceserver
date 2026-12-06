require 'tempfile'
require 'json'
require 'sequenceserver/artifact_access'
require 'sequenceserver/sequence'

module SequenceServer
  module MatchedFasta
    def self.open(job)
      if (record = ArtifactAccess.readiness(job))
        return ArtifactAccess.open_ready(job, record, 'matched_fasta')
      end
      ArtifactAccess.ensure_generation!(job)
      path = File.join(job.dir, 'sequenceserver-matched_fasta_report.fa')
      unless File.exist?(path)
        report = BLAST::Report.new(job)
        raise ArtifactAccess::Unavailable unless report.done?
        data = JSON.parse(report.to_json)
        ids = data.fetch('queries').flat_map { |query| query.fetch('hits').map { |hit| hit.fetch('id') } }.uniq
        fasta = if ids.empty?
                  ''
                else
                  Sequence::Retriever.new(ids, job.databases.map(&:id)).sequences
                    .map { |sequence| sequence.fasta + "\n" }.join
                end
        Consistency.store.atomic_write(path, fasta)
      end
      File.open(path, File::RDONLY | File::NOFOLLOW).tap(&:binmode)
    end

    # A saved FASTA is the only input for a ready job, even if current DBs differ.
    def self.select(file, requested)
      selected = {}
      current = nil
      title = nil
      sequence = +''
      save = lambda do
        if current && requested.include?(current)
          raise ArtifactAccess::Unavailable if selected.key?(current)
          selected[current] = { id: current, title: title, value: sequence }
        end
      end
      file.each_line do |line|
        line.force_encoding(Encoding::UTF_8)
        raise ArtifactAccess::Unavailable unless line.valid_encoding?
        if line.start_with?('>')
          save.call
          current, title = line[1..].strip.split(/\s+/, 2)
          sequence = +''
        elsif current
          sequence << line.strip if requested.include?(current)
        elsif !line.strip.empty?
          raise ArtifactAccess::Unavailable
        end
      end
      save.call
      raise ArtifactAccess::Unavailable unless selected.keys.sort == requested.uniq.sort

      requested.uniq.map { |id| selected.fetch(id) }
    ensure
      file.close
    end

    def self.fasta(records)
      records.map do |record|
        header = ">#{record.fetch(:id)} #{record[:title]}"
        ([header] + record.fetch(:value).scan(/.{1,60}/)).join("\n") + "\n"
      end.join
    end
  end
end
