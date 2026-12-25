require 'tempfile'
require 'sequenceserver/artifact_access'
require 'forwardable'

module SequenceServer
  module BLAST
    # Formatter is invoked during report generation or for results download to
    # convert BLAST+ archive file to other formats. Formatter generates output
    # in Job#dir. Output files persist till the job itself is deleted. Calling
    # Formatter a second time (for the same input job and output format) will
    # return saved ouput.
    class Formatter
      class << self
        alias run new

        def filename(type)
          "sequenceserver-#{type}_report.#{OUTFMT.fetch(type)[1]}"
        end
      end

      extend Forwardable
      def_delegators SequenceServer, :config, :sys

      def initialize(job, type)
        @job = job
        @type = type

        raise InputError, 'Unsupported report format' unless OUTFMT.key?(type)
        @format, @mime, @specifiers = OUTFMT[type]
        run
      end

      attr_reader :format, :mime, :specifiers

      def filepath
        @filepath ||= File.join(job.dir, filename)
      end

      def size
        @ready_size || File.size(filepath)
      end

      def filename
        @filename ||= self.class.filename(type)
      end

      def read_file
        if @ready_file
          @ready_file.rewind
          @ready_file.read
        else
          File.read(filepath)
        end
      ensure
        @ready_file.close if @ready_file && !@ready_file.closed?
      end

      private

      attr_reader :job, :type

      def run
        Consistency.store.with_job(job.id) do
          job.raise!
          if (record = ArtifactAccess.readiness(job))
            @ready_file = ArtifactAccess.open_ready(job, record, type)
            @ready_size = @ready_file.size
            @filepath = File.join(job.dir, record['artifacts'].fetch(type).fetch('path'))
            return
          end
          ArtifactAccess.ensure_generation!(job)
          return if File.exist?(filepath)

          temp = Tempfile.new(['.format-', '.tmp'], job.dir)
          begin
            command = ['blast_formatter', '-archive', job.stdout,
                       '-outfmt', [format, specifiers].compact.join(' ')]
            sys(command, path: config[:bin], dir: Consistency.store.job_root, stdout: temp.path)
            File.open(temp.path, File::RDONLY) { |file| file.fsync }
            File.rename(temp.path, filepath)
            File.open(job.dir, File::RDONLY) { |directory| directory.fsync }
          ensure
            temp.close!
          end
        end
      rescue CommandFailed
        raise SystemError, 'Report generation failed.'
      end

    end
  end
end

# References
# ----------
# [1]: http://www.ncbi.nlm.nih.gov/books/NBK1763/
