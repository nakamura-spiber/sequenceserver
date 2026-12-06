require 'json'
require 'tilt/erb'
require 'sinatra/base'

require 'sequenceserver/job'
require 'sequenceserver/blast'
require 'sequenceserver/blast/tasks'
require 'sequenceserver/report'
require 'sequenceserver/database'
require 'sequenceserver/sequence'
require 'sequenceserver/artifact_access'
require 'sequenceserver/matched_fasta'
require 'rack/csrf'

module SequenceServer
  # Controller.
  class Routes < Sinatra::Base
    # See
    # http://www.sinatrarb.com/configuration.html
    configure do
      # We don't need Rack::MethodOverride. Let's avoid the overhead.
      disable :method_override

      # Ensure exceptions never leak out of the app. Exceptions raised within
      # the app must be handled by the app.
      disable :show_exceptions, :raise_errors

      # Make it a policy to dump to 'rack.errors' any exception raised by the
      # app.
      disable :dump_errors

      # We don't want Sinatra do setup any loggers for us. We will use our own.
      set :logging, nil

      # Override in config.ru if the instance is served under a subpath
      # e.g. for example.org/our-sequenceserver set to '/our-sequenceserver'
      set :root_path_prefix, ''

      set :asset_prefix, ''

      set :layout, :'layout'
    end

    # See
    # http://www.sinatrarb.com/intro.html#Mime%20Types
    configure do
      mime_type :fasta, 'text/fasta'
      mime_type :xml,   'text/xml'
      mime_type :tsv,   'text/tsv'
    end

    configure do
      # Public, and views directory will be found here.
      set :root, File.join(__dir__, '..', '..')

      # Allow :frame_options to be configured for Rack::Protection.
      #
      # By default _any website_ can embed SequenceServer in an iframe. To
      # change this, set `:frame_options` config to :deny, :sameorigin, or
      # 'ALLOW-FROM uri'.
      set :protection, lambda {
        frame_options = SequenceServer.config[:frame_options]
        frame_options && { frame_options: frame_options }
      }

      use(
        Rack::Session::Cookie,
        key: 'rack.session.sequenceserver',
        secret: ENV.fetch('SESSION_SECRET') { SecureRandom.alphanumeric(64) }
      )

      use Rack::Csrf, raise: true unless ENV['SKIP_CSRF_PROTECTION'] == 'true'
    end

    unless ENV['SEQUENCE_SERVER_COMPRESS_RESPONSES'] == 'false'
      # Serve compressed responses.
      use Rack::Deflater
    end


    # Set JSON content type for JSON endpoints.
    before '*.json' do
      content_type 'application/json'
    end

    # Returns base HTML. Rest happens client-side: rendering the search form.
    get '/' do
      erb :search, layout: settings.layout
    end

    # Returns data that is used to render the search form client side. These
    # include available databases and user-defined search options.
    get '/searchdata.json' do
      searchdata = {
        query: Database.retrieve(params[:query]),
        database: Database.all,
        options: SequenceServer.config[:options],
        blastTaskMap: SequenceServer::BLAST::Tasks.to_h
      }

      searchdata.update(tree: Database.tree) if SequenceServer.config[:databases_widget] == 'tree'

      # If a job_id is specified, update searchdata from job meta data (i.e.,
      # query, pre-selected databases, advanced options used). Query is only
      # updated if params[:query] is not specified.
      update_searchdata_from_job(searchdata) if params[:job_id]

      searchdata.to_json
    end

    # Queues a search job and redirects to `/:jid`.
    post '/' do
      if params[:input_sequence]
        @input_sequence = params[:input_sequence]
        erb :search, layout: settings.layout
      else
        job = Job.create(job_params)
        redirect to("/#{job.id}")
      end
    end

    # Returns results for the given job id in JSON format.  Returns 202 with
    # an empty body if the job hasn't finished yet.
    get '/:jid.json' do |jid|
      job = Job.fetch(jid)
      halt 404, { error: 'Job not found' }.to_json if job.nil?
      halt 202 unless job.done?
      begin
        Consistency.store.with_job(job.id, timeout: 0) do
          job.raise!
          serve_saved_artifact(job, 'json', inline: true)
          ArtifactAccess.ensure_generation!(job)
          report = BLAST::Report.new(job)
          halt 202 unless report.done?
          if display_large_result_warning?(report.xml_file_size)
            halt 200, large_result_warning_payload(jid).to_json
          end
          report.to_json
        end
      rescue Consistency::LockTimeout
        halt 202
      end
    end

    # Returns base HTML. Rest happens client-side: polling for and rendering
    # the results.
    get '/:jid' do |jid|
      job = Job.fetch(jid)
      halt 404, File.read(File.join(settings.root, 'public/404.html')) if job.nil?

      erb :report, layout: settings.layout
    end
    # @params sequence_ids: whitespace separated list of sequence ids to
    # retrieve
    # @params database_ids: whitespace separated list of database ids to
    # retrieve the sequence from.
    # @params download: whether to return raw response or initiate file
    # download
    #
    # Use whitespace to separate entries in sequence_ids (all other chars exist
    # in identifiers) and retreival_databases (we don't allow whitespace in a
    # database's name, so it's safe).
    get '/get_sequence/' do
      job = Job.fetch(params[:job_id])
      halt 404, { error: 'Job not found' }.to_json unless job
      halt 409, { error: 'The search is not finished' }.to_json unless job.done?
      ids = params[:sequence_ids].to_s.split(',').uniq
      halt 400, { error: 'No sequence ids provided' }.to_json if ids.empty?
      Consistency.store.with_job(job.id, timeout: 30) do
        job.raise!
        records = MatchedFasta.select(MatchedFasta.open(job), ids)
        content_type :json
        { error_msgs: [], sequences: records }.to_json
      end
    end

    post '/get_sequence' do
      job = Job.fetch(params[:job_id])
      halt 404, { error: 'Job not found' }.to_json unless job
      halt 409, { error: 'The search is not finished' }.to_json unless job.done?
      ids = params[:sequence_ids].to_s.split(',').uniq
      halt 400, { error: 'No sequence ids provided' }.to_json if ids.empty?
      Consistency.store.with_job(job.id, timeout: 30) do
        job.raise!
        records = MatchedFasta.select(MatchedFasta.open(job), ids)
        basename = ids.length == 1 ? ids.first.gsub(/[^a-zA-Z0-9_.-]/, '_') : "#{ids.length}_hits"
        headers 'Content-Disposition' => "attachment; filename=\"sequenceserver-#{basename}.fa\""
        content_type :fasta
        MatchedFasta.fasta(records)
      end
    end

    # Download BLAST report in various formats.
    get '/download/:jid.:type' do |jid, type|
      halt 404, { error: 'Unsupported report type' }.to_json unless %w[json xml std_tsv full_tsv pairwise matched_fasta].include?(type)
      job = Job.fetch(jid)
      halt 404, { error: 'Job not found' }.to_json if job.nil?
      halt 409, { error: 'The search is not finished' }.to_json unless job.done?
      Consistency.store.with_job(job.id, timeout: 30) do
        job.raise!
        serve_saved_artifact(job, type)
        ArtifactAccess.ensure_generation!(job)
        if type == 'matched_fasta'
          file = MatchedFasta.open(job)
          halt 200, { 'Content-Type' => 'text/fasta', 'Content-Length' => file.size.to_s,
                      'Content-Disposition' => 'attachment; filename="sequenceserver-matched.fa"' },
               ArtifactAccess::FileBody.new(file)
        end
        if type == 'json'
          report = BLAST::Report.new(job)
          halt 202 unless report.done?
          content_type :json
          report.to_json
        else
          out = BLAST::Formatter.new(job, type)
          file = File.open(out.filepath, 'rb')
          halt 200, { 'Content-Type' => Rack::Mime.mime_type(File.extname(out.filename), 'application/octet-stream'),
                      'Content-Length' => file.size.to_s,
                      'Content-Disposition' => 'attachment; filename="' + out.filename + '"' },
               ArtifactAccess::FileBody.new(file)
        end
      end
    end

    error Consistency::AdmissionClosed, Consistency::LockTimeout do
      status 503
      headers 'Retry-After' => '5'
      message = 'The search environment is not accepting searches. Your search was not submitted.'
      if request.env['HTTP_ACCEPT'].to_s.include?('text/html')
        content_type :html
        "<p>#{message}</p>"
      else
        content_type :json
        { title: 'Search environment unavailable', message: message }.to_json
      end
    end

    # Catches any exception raised within the app and returns JSON
    # representation of the error:
    # {
    #    title: ...,     // plain text
    #    message: ...,   // plain or HTML text
    #    more_info: ..., // pre-formatted text
    # }
    #
    # If the error class defines `http_status` instance method, its return
    # value will be used to set HTTP status. HTTP status is set to 500
    # otherwise.
    #
    # If the error class defines `title` instance method, its return value
    # will be used as title. Otherwise name of the error class is used as
    # title.
    #
    # All error classes should define `message` instance method that provides
    # a short and simple explanation of the error.
    #
    # If the error class defines `more_info` instance method, its return value
    # will be used as more_info, otherwise `backtrace.join("\n")` is used as
    # more_info.
    error 400..500 do
      error = env['sinatra.error']
      return unless error

      # All errors will have a message.
      error_data = { message: error.message }

      # If error object has a title method, use that, or use name of the
      # error class as title.
      error_data[:title] = if error.respond_to? :title
                             error.title
                           else
                             error.class.name
                           end

      if error.respond_to?(:more_info)
        error_data[:more_info] = error.more_info
      elsif error.respond_to?(:backtrace) && !settings.production?
        error_data[:more_info] = error.backtrace.join("\n")
      end

      status(error.respond_to?(:http_status) ? error.http_status : 500)
      if request.env['HTTP_ACCEPT'].to_s.include?('application/json') || request.path.end_with?('.json')
        content_type :json
        error_data.to_json
      else
        content_type :html
        erb :error, locals: { error_data: error_data }, layout: true
      end
    end

    # Get the query sequences, selected databases, and advanced params used.
    def update_searchdata_from_job(searchdata)
      job = fetch_job(params[:job_id])
      return { error: 'Job not found' }.to_json if job.nil?
      return if job.imported_xml_file

      # Only read job.qfile if we are not going to use Database.retrieve.
      searchdata[:query] = File.read(job.qfile) unless params[:query]

      # Which databases to pre-select.
      searchdata[:preSelectedDbs] = job.databases

      # job.advanced may be nil in case of old jobs. In this case, we do not
      # override searchdata so that default advanced parameters can be applied.
      # Note that, job.advanced will be an empty string if a user deletes the
      # default advanced parameters from the advanced params input field. In
      # this case, we do want the advanced params input field to be empty when
      # the user hits the back button. Thus we do not test for empty string.
      method = job.method.to_sym
      if job.advanced && job.advanced !=
                         searchdata.dig(:options, method, :default, :attributes).to_a.join(' ')
        searchdata[:options] = searchdata[:options].deep_copy
        searchdata[:options][method]['last search'] = { attributes: [job.advanced] }
      end
    end

    def display_large_result_warning?(xml_file_size)
      threshold = SequenceServer.config[:large_result_warning_threshold].to_i
      return false unless threshold.positive?

      return false if params[:bypass_file_size_warning] == 'true'

      xml_file_size > threshold
    end

    def large_result_warning_payload(jid)
      {
        user_warning: 'LARGE_RESULT',
        download_links: [
          { name: 'Standard Tabular Report', url: "download/#{jid}.std_tsv" },
          { name: 'Full Tabular Report', url: "/download/#{jid}.full_tsv" },
          { name: 'Results in XML', url: "/download/#{jid}.xml" },
          { name: 'Pairwise', url: "/download/#{jid}.pairwise" },
        ]
      }
    end

    helpers do
      def serve_saved_artifact(job, type, inline: false)
        record = ArtifactAccess.readiness(job)
        return unless record

        file = ArtifactAccess.open_ready(job, record, type)
        mime = { 'json' => 'application/json', 'xml' => 'application/xml',
                 'matched_fasta' => 'text/fasta' }.fetch(type, 'text/plain')
        response_headers = { 'Content-Type' => mime, 'Content-Length' => file.size.to_s }
        unless inline
          response_headers['Content-Disposition'] = 'attachment; filename="sequenceserver-' + type + '"'
        end
        halt 200, response_headers, ArtifactAccess::FileBody.new(file)
      end

      def root_path_prefix
        settings.root_path_prefix.to_s
      end

      def build_revision
        value = File.read(File.expand_path('../../.build-revision', __dir__)).strip
        value.match?(/\A[0-9a-f]{40}\z/) ? value : nil
      rescue Errno::ENOENT
        nil
      end

      def css_asset_path
        File.join(settings.asset_prefix, 'css', 'app.min.css') + '?v=' + (build_revision || SequenceServer::VERSION)
      end

      def asset_path(file)
        File.join(settings.asset_prefix, file) + '?v=' + (build_revision || SequenceServer::VERSION)
      end

      def asset_prefix
        settings.asset_prefix
      end
    end

    private

    def fetch_job(job_id)
      Job.fetch(job_id)
    end

    # Only these request parameters may reach Job.create. Job#initialize and
    # BLAST::Job#initialize also read :id, :xml and :num_threads, which end up
    # in file paths and in the shell command, so they must never come from the
    # request.
    def job_params
      {
        method: params[:method],
        sequence: params[:sequence],
        databases: params[:databases],
        advanced: params[:advanced]
      }
    end
  end
end
