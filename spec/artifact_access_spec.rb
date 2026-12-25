require 'tmpdir'
require 'fileutils'
require 'digest'
require 'json'
require 'sequenceserver/artifact_access'

RSpec.describe SequenceServer::ArtifactAccess do
  let(:contract) { SequenceServer::Consistency }
  let(:id) { '00000000-0000-4000-8000-000000000002' }
  let(:release) { 'fixture:test:aaaaaaaaaaaaaaaa' }

  around do |example|
    Dir.mktmpdir('artifact-access-', File.realpath(Dir.tmpdir)) do |root|
      @root = root
      @job = Struct.new(:id, :dir).new(id, File.join(root, id))
      FileUtils.mkdir_p([@job.dir, File.join(@job.dir, '.blast'), File.join(root, 'control'), File.join(root, 'locks')])
      @old = contract.store
      contract.store = contract::Store.new(
        control_root: File.join(root, 'control'), lock_root: File.join(root, 'locks')
      )
      @submission = {
        'schema_version' => 2, 'job_id' => id, 'submitted_at' => '2026-12-06T00:00:00Z',
        'program' => 'blastp', 'origin' => 'production', 'query_sha256' => 'a' * 64,
        'parameters' => [], 'databases' => [{
          'schema_version' => 1, 'database_path' => '/db/fixture/test', 'release_id' => release,
          'provenance_id' => '00000000-0000-4000-8000-000000000001'
        }]
      }
      contract.store.create_json(File.join(@job.dir, contract::SUBMISSION_FILE),
                                 @submission, kind: :submission)
      @ready = {
        'schema_version' => 2, 'job_id' => id, 'ready_at' => '2026-12-06T00:00:00Z',
        'release_ids' => [release], 'artifacts' => {}
      }
      contract::REQUIRED_REPORTS.each do |type|
        name = "saved-#{type}"
        File.binwrite(File.join(@job.dir, name), type == 'json' ? '{}' : type)
        @ready['artifacts'][type] = {
          'schema_version' => 1, 'path' => name,
          'sha256' => Digest::SHA256.file(File.join(@job.dir, name)).hexdigest
        }
      end
      example.run
    ensure
      contract.store = @old
    end
  end

  def publish_ready(record = @ready)
    contract.store.atomic_json(File.join(@job.dir, contract::ARTIFACTS_FILE),
                               record, kind: :readiness)
  end

  it 'serves a verified open inode after unlink without needing any current database' do
    publish_ready
    contract.store.with_job(id) do
      record = described_class.readiness(@job)
      file = described_class.open_ready(@job, record, 'json')
      File.unlink(File.join(@job.dir, record['artifacts']['json']['path']))
      body = described_class::FileBody.new(file)
      bytes = []
      body.each { |chunk| bytes << chunk }
      expect(bytes.join).to eq('{}')
      expect(file).to be_closed
    end
  end

  it 'fails closed on corrupt readiness rather than authorizing regeneration' do
    File.write(File.join(@job.dir, contract::ARTIFACTS_FILE), '{"broken":true}')
    expect { described_class.readiness(@job) }.to raise_error(described_class::Unavailable)
  end

  it 'rejects another job or release and corrupted saved bytes' do
    publish_ready
    @ready['job_id'] = '00000000-0000-4000-8000-000000000003'
    publish_ready
    expect { described_class.readiness(@job) }.to raise_error(described_class::Unavailable)
    @ready['job_id'] = id
    @ready['release_ids'] = ['fixture:other:aaaaaaaaaaaaaaaa']
    publish_ready
    expect { described_class.readiness(@job) }.to raise_error(described_class::Unavailable)
    @ready['release_ids'] = [release]
    publish_ready
    File.write(File.join(@job.dir, 'saved-json'), 'changed')
    expect { described_class.open_ready(@job, @ready, 'json') }
      .to raise_error(described_class::Unavailable)
  end

  it 'permits generation only for the same release identities, not a new release or legacy absence' do
    map = {
      'schema_version' => 1, 'provenance_id' => '00000000-0000-4000-8000-000000000099',
      'databases' => { '/db/fixture/test' => release }
    }
    path = File.join(@root, 'control', 'releases.json')
    contract.store.atomic_json(path, map, kind: :session_map)
    expect(described_class.ensure_generation!(@job)).to eq(true)
    map['databases']['/db/fixture/test'] = 'fixture:other:bbbbbbbbbbbbbbbb'
    contract.store.atomic_json(path, map, kind: :session_map)
    expect { described_class.ensure_generation!(@job) }.to raise_error(described_class::Unavailable)
    File.unlink(File.join(@job.dir, contract::SUBMISSION_FILE))
    expect { described_class.ensure_generation!(@job) }.to raise_error(described_class::Unavailable)
  end
end
