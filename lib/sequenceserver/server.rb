require 'rackup/handler/webrick'
require 'sequenceserver/access_log'
require 'sequenceserver/consistency'

module SequenceServer
  # Simple wrapper around WEBrick and Rack::Handler::WEBrick to host
  # SequenceServer standalone.
  class Server
    # Managed workers collect one structured record per request, without queries.
    class LoggedHTTPServer < WEBrick::HTTPServer
      def access_log(_config, request, response)
        SequenceServer::AccessLog.write($stdout, request, response)
      end
    end

    class << self
      def run(*args)
        new(*args).start
      end
    end

    def initialize(app)
      @app = app
      @managed = Consistency.managed?
    end

    attr_reader :app

    # Start server. Raises Errno::EADDRINUSE if port is in use by another
    # process. Raises Errno::EACCES if binding to the port requires root
    # privilege.
    def start
      setup_signal_handlers
      @server = server_class.new(options)
      @server.mount '/', Rackup::Handler::WEBrick, app
      @server.start
    end

    # Stop server.
    def stop
      @server.shutdown
    end

    # Options Hash passed to WEBrick::HTTPServer.
    def options
      @options ||= begin
        config = app.config
        logdev = $stderr if !@managed && app.verbose?
        {
          BindAddress: config[:host],
          Port: config[:port],
          StartCallback: proc { app.on_start },
          StopCallback: proc { app.on_stop },
          OutputBufferSize: 5,
          AccessLog: logdev ? [[logdev, WEBrick::AccessLog::COMMON_LOG_FORMAT]] : [],
          Logger: WEBrick::Log.new(logdev || File::NULL)
        }
      end
    end

    private

    def server_class
      @managed ? LoggedHTTPServer : WEBrick::HTTPServer
    end

    def setup_signal_handlers
      %i[INT TERM].each do |sig|
        trap sig do
          stop
        end
      end
    end
  end
end
