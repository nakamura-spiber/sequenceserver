require 'spec_helper'
require 'rack/test'
require 'tmpdir'
require 'timeout'

RSpec.describe 'native production search and reports' do
  include Rack::Test::Methods
  def app
    SequenceServer::Routes
  end

  before do
    @root = Dir.mktmpdir
    @previous = SequenceServer::Consistency.store
    @control = File.join(@root, 'control')
    FileUtils.mkdir_p([@control, File.join(@root, 'locks')])
    stub_const('SequenceServer::DOTDIR', File.join(@root, 'jobs'))
    @store = SequenceServer::Consistency::Store.new(
      control_root: @control, lock_root: File.join(@root, 'locks')
    )
    SequenceServer.init(database_dir: File.join(__dir__, 'database/v5/sample'),
                        job_mode: 'managed', num_threads: 1, job_lifetime: 'Infinity')
    SequenceServer::Consistency.store = @store
    File.write(File.join(@control, 'admission.lock'), '')
    File.write(File.join(@control, 'admission'), 'open')
    @database = SequenceServer::Database.all.find { |db| db.type == 'protein' }
    @release = 'fixture:native:aaaaaaaaaaaaaaaa'
    @store.atomic_json(File.join(@control, 'releases.json'), {
      'schema_version' => 1, 'provenance_id' => '00000000-0000-4000-8000-000000000001',
      'databases' => { @database.name => @release }
    }, kind: :session_map)
    get '/'
    @token = Rack::Csrf.token(last_request.env)
  end

  after do
    SequenceServer::Consistency.store = @previous
    FileUtils.remove_entry(@root)
  end

  it 'keeps queued and interrupted jobs out of every formatter and shows the saved error' do
    allow(SequenceServer::Job).to receive(:enqueue) { |job| job }
    job = SequenceServer::Job.create(method: 'blastp', sequence: '>queued synthetic',
                                     databases: [@database.id], advanced: '')
    expect(SequenceServer::BLAST::Formatter).not_to receive(:new)
    expect(SequenceServer::BLAST::Report).not_to receive(:new)
    expect(SequenceServer::Sequence::Retriever).not_to receive(:new)
    get "/#{job.id}.json"
    expect(last_response.status).to eq(202)
    %w[xml std_tsv full_tsv pairwise matched_fasta json].each do |type|
      get "/download/#{job.id}.#{type}"
      expect(last_response.status).to eq(409)
    end
    get '/get_sequence/', job_id: job.id, sequence_ids: 'original'
    expect(last_response.status).to eq(409)
    message = 'Error: The search environment stopped before this job finished. Please submit it again.'
    @store.with_job(job.id) { @store.atomic_write(job.stderr, message) }
    job.mark_unfinished!
    (["/#{job.id}.json"] + %w[xml std_tsv full_tsv pairwise matched_fasta json].map { |type| "/download/#{job.id}.#{type}" }).each do |path|
      get path, {}, 'HTTP_ACCEPT' => 'application/json'
      expect(last_response.status).to eq(400), path
      expect(JSON.parse(last_response.body)['more_info']).to include(message)
    end
    get '/get_sequence/', { job_id: job.id, sequence_ids: 'original' }, 'HTTP_ACCEPT' => 'application/json'
    expect(last_response.status).to eq(400)
    expect(JSON.parse(last_response.body)['more_info']).to include(message)
    expect(File).not_to exist(job.stdout)
  end

  it 'executes an admitted BLAST job, formats all reports and retains original matched FASTA' do
    post '/', sequence: ">synthetic\nMNTLWLSLWDYPGKLPLNFMVFDTKDDLQAAYWRDPYSIPLAVIFEDPQPISQRLIYEIRTNPSYTLPPPPTKLYSAPI",
              method: 'blastp', databases: [@database.id], advanced: '-evalue 0.05', _csrf: @token
    expect(last_response.status).to eq(302)
    id = last_response.location.split('/').last
    job = Timeout.timeout(30) do
      loop do
        loaded = SequenceServer::Job.fetch(id)
        break loaded if loaded.done?
        sleep 0.01
      end
    end
    unless job.exitstatus == 0
      destination = File.join(__dir__, 'tmp', "native-failed-#{job.id}")
      FileUtils.mkdir_p(File.dirname(destination))
      FileUtils.cp_r(job.dir, destination)
    end
    expect(job.exitstatus).to eq(0), "exitstatus=#{job.exitstatus.inspect}; stderr=#{File.read(job.stderr).inspect}; class=#{job.class}"
    submission = @store.read_json(File.join(job.dir, SequenceServer::Consistency::SUBMISSION_FILE), kind: :submission)
    expect(submission['databases'].first['release_id']).to eq(@release)
    get "/#{id}.json"
    expect(last_response.status).to eq(200), last_response.body
    data = JSON.parse(last_response.body)
    ids = data.fetch('queries').flat_map { |q| q.fetch('hits').map { |hit| hit.fetch('id') } }.uniq
    expect(ids).not_to be_empty
    # Rendering populated the index. Neither selecting individual hits nor
    # generating the complete FASTA should parse the report again.
    expect(SequenceServer::BLAST::Report).not_to receive(:new)
    get '/get_sequence/', job_id: id, sequence_ids: ids.first
    expect(last_response.status).to eq(200), last_response.body
    post '/get_sequence', job_id: id, sequence_ids: ids.first, _csrf: @token
    expect(last_response.status).to eq(200), last_response.body
    expect(last_response.body).to start_with(">#{ids.first} ")
    get '/get_sequence/', job_id: id, sequence_ids: 'not-a-report-hit'
    expect(last_response.status).to eq(409)
    %w[xml std_tsv full_tsv pairwise matched_fasta].each do |type|
      get "/download/#{id}.#{type}"
      expect(last_response.status).to eq(200), "#{type}: #{last_response.body}"
      expect(last_response.body).not_to be_empty
    end
    get '/get_sequence/', job_id: id, sequence_ids: ids.first
    expect(last_response.status).to eq(200), last_response.body
    expect(JSON.parse(last_response.body)['sequences'].first['id']).to eq(ids.first)
    # A changed session cannot authorize regeneration, even when formatter files exist.
    @store.atomic_json(File.join(@control, 'releases.json'), {
      'schema_version' => 1, 'provenance_id' => '00000000-0000-4000-8000-000000000002',
      'databases' => { @database.name => 'fixture:new:bbbbbbbbbbbbbbbb' }
    }, kind: :session_map)
    get "/#{id}.json"
    expect(last_response.status).to eq(409)
    get '/get_sequence/', job_id: id, sequence_ids: ids.first
    expect(last_response.status).to eq(409)
  end
end
