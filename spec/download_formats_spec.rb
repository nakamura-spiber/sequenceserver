# frozen_string_literal: true

require 'spec_helper'
require 'rack/test'

RSpec.describe 'Report download formats' do
  include Rack::Test::Methods

  let(:app) { SequenceServer::Routes }
  let(:job) { SequenceServer::Job.new.tap { |record| record.send(:done!, 0) } }
  let(:formats) { SequenceServer::BLAST::OUTFMT }

  before do
    allow(SequenceServer).to receive(:config).and_return(frame_options: nil)
    expect(SequenceServer).not_to receive(:sys)
  end

  it 'serves every upstream formatter type in standalone mode including binary formats' do
    formats.each do |type, (_, extension)|
      filename = "sequenceserver-#{type}_report.#{extension}"
      bytes = "test #{type}\x00\xFF".b
      File.binwrite(File.join(job.dir, filename), bytes)
      get "/download/#{job.id}.#{type}"
      expect(last_response.status).to eq(200), type
      expect(last_response.body.b).to eq(bytes)
      expect(last_response['Content-Disposition']).to eq(%(attachment; filename="#{filename}"))
      expect(last_response.media_type).to eq(Rack::Mime.mime_type(".#{extension}"))
    end
  end

  it 'rejects unknown standalone formats before attempting any generation' do
    get "/download/#{job.id}.unknown"
    expect(last_response.status).to eq(404)
    expect(last_response.body).to include('Unsupported report type')
  end

  it 'restricts managed downloads to the declared saved formats' do
    root = SequenceServer::DOTDIR
    worker = SequenceServer::Consistency::Store.new(control_root: root, lock_root: root)
    allow(SequenceServer::Consistency).to receive(:store).and_return(worker)
    (formats.keys - SequenceServer::Consistency::REQUIRED_REPORTS).each do |type|
      get "/download/#{job.id}.#{type}"
      expect(last_response.status).to eq(404), type
      expect(last_response.body).to include('Unsupported report type')
    end
  end
end
