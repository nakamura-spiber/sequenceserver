require 'spec_helper'
require 'rack/test'
require 'tmpdir'

RSpec.describe 'saved report HTTP compatibility' do
  include Rack::Test::Methods

  def app
    SequenceServer::Routes
  end

  before do
    @root = Dir.mktmpdir('saved-routes-', File.realpath(Dir.tmpdir))
    @old_store = SequenceServer::Consistency.store
    @control = File.join(@root, 'control')
    FileUtils.mkdir_p([@control, File.join(@root, 'locks')])
    stub_const('SequenceServer::DOTDIR', File.join(@root, 'jobs'))
    @store = SequenceServer::Consistency::Store.new(
      control_root: @control, lock_root: File.join(@root, 'locks')
    )
    SequenceServer::Consistency.store = @store
    allow(SequenceServer).to receive(:config).and_return(frame_options: nil)
    @job = SequenceServer::Job.new
    @job.send(:done!, 0)
    @bytes = {}
    @ready = {
      'schema_version' => 2, 'job_id' => @job.id,
      'ready_at' => '2026-12-06T00:00:00Z',
      'release_ids' => ['legacy:poc:fixture'], 'artifacts' => {}
    }
    SequenceServer::Consistency::REQUIRED_REPORTS.each do |type|
      @bytes[type] = case type
                     when 'json' then '{"saved":"original release"}'
                     when 'matched_fasta' then ">original Prior release\nACDEFG\n"
                     else "saved #{type}\n"
                     end
      File.write(File.join(@job.dir, type), @bytes[type])
      @ready['artifacts'][type] = {
        'schema_version' => 1, 'path' => type,
        'sha256' => Digest::SHA256.hexdigest(@bytes[type])
      }
    end
    @store.atomic_json(File.join(@job.dir, SequenceServer::Consistency::ARTIFACTS_FILE),
                       @ready, kind: :readiness)
    File.write(File.join(@control, 'releases.json'), 'current release unavailable')
    expect(SequenceServer::BLAST::Report).not_to receive(:new)
    expect(SequenceServer::BLAST::Formatter).not_to receive(:new)
    expect(SequenceServer::Sequence::Retriever).not_to receive(:new)
  end

  after do
    SequenceServer::Consistency.store = @old_store
    FileUtils.remove_entry(@root)
  end

  it 'serves saved JSON and every required download without current databases or formatting' do
    get "/#{@job.id}.json"
    expect(last_response.status).to eq(200)
    expect(last_response.body).to eq(@bytes['json'])
    @bytes.each do |type, bytes|
      get "/download/#{@job.id}.#{type}"
      expect(last_response.status).to eq(200)
      expect(last_response.body).to eq(bytes)
    end
  end

  it 'views and downloads original matched sequences through the saved job identity' do
    get '/get_sequence/', job_id: @job.id, sequence_ids: 'original', database_ids: 'different'
    expect(last_response.status).to eq(200)
    expect(JSON.parse(last_response.body)['sequences']).to eq(
      [{ 'id' => 'original', 'title' => 'Prior release', 'value' => 'ACDEFG' }]
    )
    get '/' # Render a token before the response cookie is committed.
    expect(last_response.status).to eq(200)
    token = Rack::Csrf.token(last_request.env)
    post '/get_sequence', job_id: @job.id, sequence_ids: 'original', _csrf: token
    expect(last_response.status).to eq(200)
    expect(last_response.body).to eq(@bytes['matched_fasta'])
  end

  it 'returns a clear unavailable response for corrupt saved bytes and never regenerates' do
    File.write(File.join(@job.dir, 'json'), 'corrupted')
    get "/#{@job.id}.json"
    expect(last_response.status).to eq(409)
    expect(last_response.body).to include('saved results')
  end

  it 'checks the saved XML size before opening large JSON, with an explicit bypass and direct downloads' do
    allow(SequenceServer).to receive(:config).and_return(frame_options: nil, large_result_warning_threshold: 1)
    allow(@store).to receive(:open_artifact).and_call_original
    get "/#{@job.id}.json"
    expect(last_response.status).to eq(200)
    warning = JSON.parse(last_response.body)
    expect(warning.fetch('user_warning')).to eq('LARGE_RESULT')
    expect(warning.fetch('download_links').map { |link| link['url'] }).to contain_exactly(
      *%w[std_tsv full_tsv xml pairwise].map { |type| "download/#{@job.id}.#{type}" }
    )
    expect(@store).not_to have_received(:open_artifact)
    get "/#{@job.id}.json", bypass_file_size_warning: 'true'
    expect(last_response.body).to eq(@bytes['json'])
    get "/download/#{@job.id}.json"
    expect(last_response.body).to eq(@bytes['json'])
  end

  it 'does not warn at the exact threshold and refuses a nonregular saved XML file' do
    allow(SequenceServer).to receive(:config).and_return(
      frame_options: nil, large_result_warning_threshold: @bytes['xml'].bytesize
    )
    get "/#{@job.id}.json"
    expect(last_response.body).to eq(@bytes['json'])
    path = File.join(@job.dir, 'xml')
    File.unlink(path)
    File.symlink('json', path)
    get "/#{@job.id}.json"
    expect(last_response.status).to eq(409)
  end

  it 'provides a filename with the correct extension and media type for every saved download' do
    {
      'std_tsv' => %w[std_tsv_report.tsv text/tab-separated-values],
      'full_tsv' => %w[full_tsv_report.tsv text/tab-separated-values],
      'pairwise' => %w[pairwise_report.txt text/plain],
      'xml' => %w[xml_report.xml application/xml],
      'matched_fasta' => %w[matched.fa text/fasta],
      'json' => %w[json_report.json application/json]
    }.each do |type, (filename, mime)|
      get "/download/#{@job.id}.#{type}"
      expect(last_response['Content-Disposition']).to eq(%(attachment; filename="sequenceserver-#{filename}"))
      expect(last_response.media_type).to eq(mime)
      expect(last_response.body).to eq(@bytes[type])
    end
  end

  it 'distinguishes busy results from a refused submission and keeps polling on a busy JSON report' do
    allow(@store).to receive(:with_job).and_raise(SequenceServer::Consistency::LockTimeout)
    get "/#{@job.id}.json"
    expect(last_response.status).to eq(202)
    get "/download/#{@job.id}.xml", {}, 'HTTP_ACCEPT' => 'text/html'
    expect(last_response.status).to eq(503)
    expect(last_response['Retry-After']).to eq('5')
    expect(last_response.body).to include('busy')
    expect(last_response.body).not_to include('submitted')
    get '/get_sequence/', job_id: @job.id, sequence_ids: 'original'
    expect(last_response.status).to eq(503)
    expect(JSON.parse(last_response.body).fetch('message')).to include('busy')
  end
end
