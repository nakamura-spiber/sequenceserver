# frozen_string_literal: true

require 'stringio'

module SequenceServer
  # Report delivery runs under the job lock. Only browser views need the
  # large-result warning. Downloads always return the requested format.
  module ReportRoutes
    DOWNLOAD_LABELS = {
      'std_tsv' => 'Standard Tabular Report', 'full_tsv' => 'Full Tabular Report',
      'xml' => 'Results in XML', 'pairwise' => 'Pairwise'
    }.freeze

    def downloadable_report?(type)
      Consistency::REQUIRED_REPORTS.include?(type) || (!Consistency.managed? && BLAST::OUTFMT.key?(type))
    end

    def report_json(job)
      record = ArtifactAccess.readiness(job)
      report = build_report(job) unless record
      warn_if_large(job) { record ? ArtifactAccess.saved_xml_size(job, record) : report.xml_file_size }
      return serialize_report(report) if report

      stream_report(ArtifactAccess.open_ready(job, record, 'json'), 'json')
    end

    def download_report(job, type)
      record = ArtifactAccess.readiness(job)
      file = record ? ArtifactAccess.open_ready(job, record, type) : open_report(job, type)
      attachment report_filename(type)
      stream_report(file, type)
    end

    private

    def build_report(job)
      # An imported XML document is already complete and uses no database.
      ArtifactAccess.ensure_generation!(job) unless imported_xml(job)
      report = BLAST::Report.new(job)
      halt 202 unless report.done?
      report
    end

    def serialize_report(report)
      json = report.to_json
      # Report#queries is already populated. A first "View sequence" click
      # should not have to parse the XML and TSV a second time.
      job = report.job
      ReportHitIds.new(job).fetch { report } if Consistency.managed? && !imported_xml(job)
      json
    end

    def imported_xml(job)
      job.imported_xml_file if job.respond_to?(:imported_xml_file)
    end

    def open_report(job, type)
      return StringIO.new(serialize_report(build_report(job))) if type == 'json'

      if (xml = imported_xml(job))
        halt 404 unless type == 'xml'

        return File.open(xml, 'rb')
      end
      return MatchedFasta.open(job) if type == 'matched_fasta'

      File.open(BLAST::Formatter.new(job, type).filepath, 'rb')
    end

    def report_filename(type)
      case type
      when 'matched_fasta' then 'sequenceserver-matched.fa'
      when 'json' then 'sequenceserver-json_report.json'
      else BLAST::Formatter.filename(type)
      end
    end

    def stream_report(file, type)
      mime = Rack::Mime.mime_type(File.extname(report_filename(type)))
      halt 200, { 'Content-Type' => mime, 'Content-Length' => file.size.to_s }, ArtifactAccess::FileBody.new(file)
    end

    def warn_if_large(job)
      threshold = SequenceServer.config[:large_result_warning_threshold].to_i
      return unless threshold.positive? && params[:bypass_file_size_warning] != 'true' && yield > threshold

      halt 200, { user_warning: 'LARGE_RESULT', download_links: report_links(job) }.to_json
    end

    def report_links(job)
      labels = imported_xml(job) ? DOWNLOAD_LABELS.slice('xml') : DOWNLOAD_LABELS
      labels.map do |type, label|
        { name: label, url: "download/#{Rack::Utils.escape(job.id)}.#{type}" }
      end
    end
  end
end
