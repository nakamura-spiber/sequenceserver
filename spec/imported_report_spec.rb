# frozen_string_literal: true

require 'spec_helper'
require 'rack/test'

RSpec.describe 'Imported XML reports' do
  include Rack::Test::Methods

  let(:app) { SequenceServer }
  let(:xml) { File.join(__dir__, 'dotdir/blast_2.9.0/blastn_nohits/BLASTN_NO_HITS_XML_2.9.0.xml') }
  let(:job) { SequenceServer::BLAST::Job.new(xml: xml) }

  around do |example|
    Dir.mktmpdir('import-', File.realpath(Dir.tmpdir)) do |root|
      @root = root
      example.run
    end
  end

  before do
    stub_const('SequenceServer::DOTDIR', File.join(@root, 'jobs'))
    allow(SequenceServer).to receive(:config).and_return(frame_options: nil, cloud_share_url: 'disabled')
    expect(SequenceServer).not_to receive(:sys)
    expect(SequenceServer::BLAST::Formatter).not_to receive(:run)
    expect(SequenceServer::ArtifactAccess).not_to receive(:ensure_generation!)
  end

  %w[standalone managed].each do |mode|
    it "opens and downloads self-contained imports in #{mode} mode without a release map" do
      store = if mode == 'managed'
                SequenceServer::Consistency::Store.new(control_root: @root, lock_root: @root)
              else
                SequenceServer::Consistency::Store.standalone(SequenceServer::DOTDIR)
              end
      allow(SequenceServer::Consistency).to receive(:store).and_return(store)
      get "/#{job.id}.json"
      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body).fetch('imported_xml')).to be(true)
      get "/download/#{job.id}.json"
      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body).fetch('imported_xml')).to be(true)
      get "/download/#{job.id}.xml"
      expect(last_response.status).to eq(200)
      expect(last_response.body).to eq(File.binread(xml))
      get "/download/#{job.id}.pairwise"
      expect(last_response.status).to eq(404)
    end
  end
end
