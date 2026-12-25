# frozen_string_literal: true

require 'spec_helper'
require 'rack/test'

RSpec.describe 'Result sharing' do
  include Rack::Test::Methods

  let(:app) { SequenceServer::Routes }
  let(:job) { instance_double(SequenceServer::BLAST::Job, id: SecureRandom.uuid, done?: true) }
  let(:endpoint) { 'https://example.invalid/test' }
  let(:email) { 'test@example.invalid' }

  before do
    allow(SequenceServer).to receive(:config).and_return(frame_options: nil, cloud_share_url: endpoint)
    allow(SequenceServer::Job).to receive(:fetch).with(job.id).and_return(job)
    get "/#{job.id}"
    @token = Rack::Csrf.token(last_request.env)
  end

  def submit
    post '/cloud_share', { job_id: job.id, sender_email: email }.to_json,
         'CONTENT_TYPE' => 'application/json', 'HTTP_X_CSRF_TOKEN' => @token
  end

  it 'sends a standalone result to the configured endpoint only on an explicit request' do
    expect(last_response.body).to include('data-job-mode="standalone"')
    archive = double('archive')
    expect(job).to receive(:as_archived_file).and_yield(archive)
    payload = { shared_job: { sender: { email: email }, archived_job_file: archive, original_job_id: job.id } }
    expect(RestClient).to receive(:post).with(endpoint, payload).and_return(double(body: '{"shareable_url":"example"}'))
    submit
    expect(last_response.status).to eq(200)
    expect(JSON.parse(last_response.body)).to eq('shareable_url' => 'example')
  end

  it 'keeps managed mode private even with a configured endpoint' do
    allow(SequenceServer::Consistency).to receive(:store).and_return(SequenceServer::Consistency::Store.new)
    get "/#{job.id}"
    expect(last_response.body).to include('data-job-mode="managed"')
    expect(SequenceServer::CloudShare).not_to be_enabled
    expect(job).not_to receive(:as_archived_file)
    expect(RestClient).not_to receive(:post)
    submit
    expect(last_response.status).to eq(404)
  end

  it 'never uploads an unfinished job or a job on a server with sharing disabled' do
    allow(job).to receive(:done?).and_return(false)
    expect(RestClient).not_to receive(:post)
    submit
    expect(last_response.status).to eq(422)
    allow(SequenceServer).to receive(:config).and_return(frame_options: nil, cloud_share_url: 'disabled')
    submit
    expect(last_response.status).to eq(503)
  end
end
