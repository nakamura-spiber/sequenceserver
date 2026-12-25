# frozen_string_literal: true

require 'spec_helper'
require 'stringio'

RSpec.describe SequenceServer::Server do
  def log_request(managed:, verbose:)
    allow(SequenceServer::Consistency).to receive(:managed?).and_return(managed)
    app = double(config: { host: '127.0.0.1', port: 4567 }, verbose?: verbose)
    wrapper = described_class.new(app)
    allow(wrapper).to receive(:setup_signal_handlers)
    options = wrapper.options
    options[:DoNotListen] = true
    allow_any_instance_of(WEBrick::HTTPServer).to receive(:start) { |server| exercise_logs(server) }
    wrapper.start
  ensure
    options[:Logger].close
  end

  def exercise_logs(server)
    config = server.config
    request = WEBrick::HTTPRequest.new(config)
    request.parse(StringIO.new("GET /sample?data=private HTTP/1.1\r\nHost: localhost\r\n\r\n"))
    allow(request).to receive(:peeraddr).and_return(['AF_INET', 4567, 'localhost', '127.0.0.1'])
    server.access_log(config, request, WEBrick::HTTPResponse.new(config))
    server.logger.error('test server error')
  end

  it 'keeps normal standalone requests and WEBrick errors off the terminal' do
    expect { log_request(managed: false, verbose: false) }
      .to output('').to_stdout.and output('').to_stderr
  end

  it 'uses the standalone common access log and WEBrick errors on stderr in development' do
    expect { log_request(managed: false, verbose: true) }
      .to output('').to_stdout.and output(%r{"GET /sample\?data=private HTTP/1.1" 200 .*test server error}m).to_stderr
  end

  it 'emits managed JSON without request parameters or WEBrick diagnostics even in development' do
    expect { log_request(managed: true, verbose: true) }
      .to output(%r{\A\{[^\n]*"path":"/sample","status":200\}\n\z}).to_stdout.and output('').to_stderr
  end
end
