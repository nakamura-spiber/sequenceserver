require 'spec_helper'
require 'nokogiri'
require 'rack/test'

RSpec.describe 'Search and report assets' do
  include Rack::Test::Methods

  let(:app) { Rack::URLMap.new('/tools/demo' => SequenceServer::Routes) }
  let(:revision_file) { File.expand_path('../.build-revision', __dir__) }
  let(:revision) { 'a' * 40 }

  before do
    allow(SequenceServer).to receive(:config).and_return(frame_options: nil)
    allow(File).to receive(:read).and_call_original
    allow(File).to receive(:read).with(revision_file).and_return("#{revision}\n")
  end

  def page_assets(path)
    get path
    expect(last_response.status).to eq(200)
    Nokogiri::HTML(last_response.body).css('script[src], link[rel="stylesheet"], img[src]').map do |tag|
      tag['src'] || tag['href']
    end
  end

  it 'serves both pages and all their versioned assets under the Rack mount' do
    allow(SequenceServer::Job).to receive(:fetch).with('report').and_return(instance_double(SequenceServer::Job))
    common = %w[css/app.min.css vendor/font-awesome-6.5.2/css/all.min.css sequenceserver_logo.webp]
    pages = {
      '/tools/demo/' => %w[sequenceserver-search.min.js],
      '/tools/demo/report' => %w[sequenceserver-report.min.js vendor/jquery-ui-1.13.3/jquery-ui.css]
    }
    pages.each do |path, files|
      urls = page_assets(path)
      expect(urls).to match_array((common + files).map { |file| "/tools/demo/#{file}?v=#{revision}" })
      urls.each do |url|
        get url
        expect(last_response.status).to eq(200), "Failed to load #{url}"
      end
    end
  end

  it 'uses the configured application prefix when a proxy strips it' do
    allow(SequenceServer::Routes).to receive(:root_path_prefix).and_return('/proxied')
    expect(page_assets('/tools/demo/')).to include("/proxied/css/app.min.css?v=#{revision}")
  end

  it 'keeps the upstream update check in standalone mode and suppresses it for managed deployments' do
    allow(SequenceServer).to receive(:config).and_return(frame_options: nil, check_for_updates: true)
    get '/tools/demo/'
    expect(last_response.body).to include('updates.sequenceserver.com')
    allow(SequenceServer::Consistency).to receive(:managed?).and_return(true)
    get '/tools/demo/'
    expect(last_response.body).not_to include('updates.sequenceserver.com')
  end

  it 'respects a separate asset prefix and falls back to the version without a build revision' do
    allow(SequenceServer::Routes).to receive(:root_path_prefix).and_return('/proxied')
    allow(SequenceServer::Routes).to receive(:asset_prefix).and_return('/static/')
    allow(File).to receive(:read).with(revision_file).and_raise(Errno::ENOENT)
    expect(page_assets('/tools/demo/')).to include("/static/sequenceserver-search.min.js?v=#{SequenceServer::VERSION}")
  end
end
