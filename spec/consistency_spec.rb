# frozen_string_literal: true

require 'rspec'
require 'tmpdir'
require 'fileutils'
require_relative '../lib/sequenceserver/consistency'

RSpec.describe SequenceServer::Consistency do
  let(:contract) { described_class }
  let(:job_id) { '00000000-0000-4000-8000-000000000002' }
  let(:provenance_id) { '00000000-0000-4000-8000-000000000001' }
  let(:snapshot_id) { '00000000-0000-4000-8000-000000000003' }
  let(:stamp) { '2026-12-02T00:00:00Z' }
  let(:release_id) { 'fixture:test:aaaaaaaaaaaaaaaa' }
  let(:map) do
    { 'schema_version' => 1, 'provenance_id' => provenance_id,
      'databases' => { '/db/test/test' => release_id } }
  end
  let(:submission) do
    { 'schema_version' => 2, 'job_id' => job_id, 'submitted_at' => stamp,
      'program' => 'blastp', 'databases' => [
        { 'schema_version' => 1, 'database_path' => '/db/test/test',
          'release_id' => release_id, 'provenance_id' => provenance_id }
      ], 'origin' => 'production', 'query_sha256' => 'a' * 64,
      'parameters' => ['-evalue', '0.05'] }
  end
  let(:state) do
    { 'schema_version' => 1, 'job_id' => job_id, 'state' => 'queued',
      'submitted_at' => stamp, 'started_at' => nil, 'finished_at' => nil,
      'exit_status' => nil }
  end
  let(:readiness) do
    { 'schema_version' => 2, 'job_id' => job_id, 'ready_at' => stamp,
      'artifacts' => contract::REQUIRED_REPORTS.to_h do |type|
        [type, { 'schema_version' => 1, 'path' => "reports/#{type}",
                 'sha256' => Digest::SHA256.hexdigest(type) }]
      end, 'release_ids' => [release_id] }
  end
  let(:committed) do
    { 'schema_version' => 1, 'job_id' => job_id, 'snapshot_id' => snapshot_id,
      'snapshot' => {
        'schema_version' => 1,
        'name' => "jobs/#{job_id}/snapshots/#{snapshot_id}/snapshot.json",
        'generation' => 3, 'sha256' => 'a' * 64, 'size' => 100
      }, 'expiry_exception' => nil, 'expires_at' => '2027-01-01T00:00:00Z' }
  end

  around do |example|
    Dir.mktmpdir('consistency-spec-', File.realpath(Dir.tmpdir)) do |root|
      @root = root
      @control = File.join(root, 'control')
      @locks = File.join(root, 'locks')
      FileUtils.mkdir_p([@control, @locks])
      File.write(File.join(@control, 'admission.lock'), '')
      @store = contract::Store.new(control_root: @control, lock_root: @locks)
      example.run
    end
  end

  def copy(value)
    JSON.parse(JSON.generate(value))
  end

  it 'mirrors the worker contract version and file names' do
    expect(contract::FILE_CONTRACT_VERSION).to eq(1)
    expect(contract::ADMISSION_LOCK).to eq('/run/blast/control/admission.lock')
    expect(contract::ADMISSION_FILE).to eq('/run/blast/control/admission')
    expect(contract::WORKER_SESSION_FILE).to eq('/run/blast/control/releases.json')
    expect(contract::JOB_LOCK_ROOT).to eq('/run/blast/locks/jobs/')
    expect(contract::SUBMISSION_FILE).to eq('.blast/submission.json')
    expect(contract::STATE_FILE).to eq('.blast/state.json')
    expect(contract::ARTIFACTS_FILE).to eq('.blast/artifacts.json')
    expect(contract::COMMITTED_FILE).to eq('.blast/committed.json')
    expect(contract::REQUIRED_REPORTS).to eq(%w[json xml std_tsv full_tsv pairwise matched_fasta])
  end

  it 'takes a read-only admission lock and preserves its inode' do
    path = File.join(@control, 'admission.lock')
    inode = File.stat(path).ino
    File.chmod(0o400, path)
    @store.with_admission do
      @store.with_job(job_id) { expect(@store.holding_job?(job_id)).to be(true) }
    end
    expect(File.stat(path).ino).to eq(inode)
    lock_file = File.join(@locks, "#{job_id}.lock")
    expect(File).to exist(lock_file)
    @store.with_job(job_id) {}
    expect(File).to exist(lock_file)
  end

  it 'rejects admission after a job lock without hanging' do
    @store.with_job(job_id) do
      expect { @store.with_admission {} }.to raise_error(contract::LockOrderError)
    end
  end

  it 'supports nested saves of the same job without unlocking the outer region' do
    @store.with_job(job_id) do
      @store.with_job(job_id) { expect(@store.holding_job?(job_id)).to be(true) }
      expect(@store.holding_job?(job_id)).to be(true)
    end
    expect(@store.holding_job?(job_id)).to be(false)
  end

  it 'releases the lock after an exception' do
    expect { @store.with_job(job_id) { raise 'synthetic' } }.to raise_error('synthetic')
    expect { @store.with_job(job_id, timeout: 0) {} }.not_to raise_error
  end

  it 'times out when a different process holds the lock' do
    read_end, write_end = IO.pipe
    pid = fork do
      read_end.close
      @store.with_job(job_id) do
        write_end.write('locked')
        write_end.close
        sleep 20
      end
      exit! 0
    end
    write_end.close
    begin
      expect(read_end.read(6)).to eq('locked')
      expect { @store.with_job(job_id, timeout: 0.03) {} }.to raise_error(contract::LockTimeout)
    ensure
      read_end.close
      Process.kill('KILL', pid)
      Process.wait(pid)
    end
    expect { @store.with_job(job_id, timeout: 0) {} }.not_to raise_error
  end

  it 'does not treat a fork-inherited thread context as owning a parent lock' do
    @store.with_job(job_id) do
      pid = fork do
        begin
          @store.with_job(job_id, timeout: 0) {}
          exit! 1
        rescue contract::LockTimeout
          exit! 0
        end
      end
      Process.wait(pid)
      expect($?.exitstatus).to eq(0)
      expect(@store.holding_job?(job_id)).to be(true)
    end
  end

  it 'does not follow lock-file or parent-directory symlinks' do
    File.symlink(File.join(@control, 'admission.lock'), File.join(@locks, "#{job_id}.lock"))
    expect { @store.with_job(job_id) {} }.to raise_error(SystemCallError)
    linked = File.join(@root, 'linked')
    File.symlink(@control, linked)
    unsafe = contract::Store.new(control_root: linked, lock_root: @locks)
    expect { unsafe.with_admission {} }.to raise_error(contract::InvalidRecord)
  end

  it 'allows only exact open flag bytes and fails closed on missing/invalid inputs' do
    path = File.join(@control, 'admission')
    expect(@store.admission_open?).to be(false)
    ['closed', "open\n", '', 'OPEN', 'open garbage'].each do |value|
      File.write(path, value)
      expect(@store.admission_open?).to be(false)
    end
    File.write(path, 'open')
    expect(@store.admission_open?).to be(true)
    File.unlink(path)
    File.symlink(File.join(@control, 'admission.lock'), path)
    expect(@store.admission_open?).to be(false)
  end

  it 'reads the shared release map and projects DatabaseUse records' do
    @store.atomic_json(File.join(@control, 'releases.json'), map, kind: :session_map)
    expect(@store.session_map).to eq(map)
    expect(@store.database_uses(['/db/test/test'])).to eq(submission['databases'])
    expect { @store.database_uses(['/db/missing/missing']) }.to raise_error(contract::InvalidRecord)
    expect { @store.database_uses(['/db/test/test', '/db/test/test']) }.to raise_error(contract::InvalidRecord)
  end

  it 'rejects duplicate fields, non-finite numbers, extra fields and unsupported versions' do
    expect { contract.parse_json('{"schema_version":1,"schema_version":1}') }.to raise_error(contract::InvalidRecord)
    expect { contract.parse_json('{"outer":{"x":1,"\\u0078":2}}') }.to raise_error(contract::InvalidRecord)
    expect(contract.parse_json('{"x":{"x":1},"list":["x","x"]}')).to eq('x' => { 'x' => 1 }, 'list' => ['x', 'x'])
    expect { contract.parse_json('{"value":NaN}') }.to raise_error(contract::InvalidRecord)
    expect { contract.parse_json('{"value":1e400}') }.to raise_error(contract::InvalidRecord)
    mutable = contract.parse_json('{"value":1}')
    mutable['value'] = 2
    expect(mutable).to eq('value' => 2)
    expect { contract.parse_json('[' * 65 + ']' * 65) }.to raise_error(contract::InvalidRecord)
    expect { contract.validate_session_map(map.merge('unexpected' => true)) }.to raise_error(contract::InvalidRecord)
    expect { contract.validate_session_map(map.merge('schema_version' => 2)) }.to raise_error(contract::InvalidRecord)
  end

  it 'never echoes private values in malformed-record errors' do
    secret = 'synthetic-private-canary'
    expect do
      contract.validate_submission(submission.merge('query_sha256' => secret))
    end.to raise_error(contract::InvalidRecord) { |error| expect(error.message).not_to include(secret) }
  end

  it 'rejects traversal and noncanonical database paths' do
    %w[../other /db/a/../other /db//test /db/./test].each do |path|
      expect { contract.database_path!(path) }.to raise_error(contract::InvalidRecord)
    end
    expect(contract.database_path!('/fixtures/test/test')).to eq('/fixtures/test/test')
    %w[/absolute ../other a/../b a//b a/./b].each do |path|
      expect { contract.relative_path!(path) }.to raise_error(contract::InvalidRecord)
    end
  end

  it 'validates a submission and keeps production and legacy provenance separate' do
    expect(contract.validate_submission(submission)).to eq(submission)
    invalid = copy(submission)
    invalid['databases'][0]['provenance_id'] = nil
    expect { contract.validate_submission(invalid) }.to raise_error(contract::InvalidRecord)
    invalid = copy(submission)
    invalid['databases'] << copy(invalid['databases'][0])
    expect { contract.validate_submission(invalid) }.to raise_error(contract::InvalidRecord)
    imported = copy(submission)
    imported['origin'] = 'poc-import'
    imported['databases'][0].merge!('release_id' => 'legacy:poc:original', 'provenance_id' => nil)
    expect(contract.validate_submission(imported)).to eq(imported)
    imported['databases'][0]['provenance_id'] = provenance_id
    expect { contract.validate_submission(imported) }.to raise_error(contract::InvalidRecord)
  end

  it 'rejects invalid calendar dates and unzoned timestamps' do
    ['2026-02-30T00:00:00Z', '2026-01-01T25:00:00Z', '2026-01-01T00:00:00', 'private'].each do |time|
      expect { contract.validate_submission(submission.merge('submitted_at' => time)) }.to raise_error(contract::InvalidRecord)
    end
  end

  it 'requires finished outcomes but leaves legacy missing starts unknown' do
    expect(contract.validate_state(state)).to eq(state)
    finished = state.merge('state' => 'finished', 'finished_at' => stamp, 'exit_status' => 1)
    expect(contract.validate_state(finished)['started_at']).to be_nil
    expect { contract.validate_state(state.merge('exit_status' => 0)) }.to raise_error(contract::InvalidRecord)
    expect { contract.validate_state(finished.merge('finished_at' => nil)) }.to raise_error(contract::InvalidRecord)
    expect { contract.validate_state(finished.merge('exit_status' => true)) }.to raise_error(contract::InvalidRecord)
  end

  it 'requires all six distinct saved artifact paths and release identities' do
    expect(contract.validate_readiness(readiness)).to eq(readiness)
    invalid = copy(readiness)
    invalid['artifacts'].delete('matched_fasta')
    expect { contract.validate_readiness(invalid) }.to raise_error(contract::InvalidRecord)
    invalid = copy(readiness)
    invalid['artifacts']['json']['path'] = '../escape'
    expect { contract.validate_readiness(invalid) }.to raise_error(contract::InvalidRecord)
    invalid = copy(readiness)
    invalid['artifacts']['json']['path'] = invalid['artifacts']['xml']['path']
    expect { contract.validate_readiness(invalid) }.to raise_error(contract::InvalidRecord)
    expect { contract.validate_readiness(readiness.merge('release_ids' => [])) }.to raise_error(contract::InvalidRecord)
  end

  it 'binds committed snapshots to their job/snapshot IDs and expiry exception' do
    expect(contract.validate_committed(committed)).to eq(committed)
    expect { contract.validate_committed(committed.merge('expires_at' => nil)) }.to raise_error(contract::InvalidRecord)
    invalid = copy(committed)
    invalid['snapshot']['name'] = "jobs/#{snapshot_id}/snapshots/#{snapshot_id}/snapshot.json"
    expect { contract.validate_committed(invalid) }.to raise_error(contract::InvalidRecord)
    indefinite = committed.merge(
      'expires_at' => nil,
      'expiry_exception' => { 'schema_version' => 1, 'until' => nil, 'reason' => 'D7',
                              'decided_by' => 'fixture-owner', 'decision_reference' => 'fixture' }
    )
    expect(contract.validate_committed(indefinite)).to eq(indefinite)
    invalid = copy(indefinite)
    invalid['expiry_exception']['until'] = '2027-02-01T00:00:00Z'
    invalid['expires_at'] = '2027-01-01T00:00:00Z'
    expect { contract.validate_committed(invalid) }.to raise_error(contract::InvalidRecord)
  end

  it 'atomically preserves the previous file when replacement fails before rename' do
    path = File.join(@root, 'state')
    @store.atomic_write(path, 'previous')
    allow(File).to receive(:rename).and_raise(IOError, 'injected rename failure')
    expect { @store.atomic_write(path, 'next') }.to raise_error(IOError)
    expect(File.read(path)).to eq('previous')
    expect(Dir.children(@root).grep(/\.tmp$/)).to be_empty
  end

  it 'publishes an immutable record once with stable inode and complete bytes' do
    path = File.join(@root, 'submission.json')
    @store.create_json(path, submission, kind: :submission)
    inode = File.stat(path).ino
    expect(@store.read_json(path, kind: :submission)).to eq(submission)
    expect(File.stat(path).nlink).to eq(1)
    expect { @store.create_json(path, submission, kind: :submission) }.to raise_error(Errno::EEXIST)
    expect(File.stat(path).ino).to eq(inode)
    expect(JSON.parse(File.read(path))).to eq(submission)
    expect(Dir.children(@root).grep(/\.tmp$/)).to be_empty
  end

  it 'makes exactly one concurrent immutable publisher win' do
    path = File.join(@root, 'submission.json')
    results = Queue.new
    threads = 8.times.map do
      Thread.new do
        begin
          @store.create_json(path, submission, kind: :submission)
          results << :created
        rescue Errno::EEXIST
          results << :existing
        end
      end
    end
    threads.each(&:join)
    outcomes = 8.times.map { results.pop }
    expect(outcomes.count(:created)).to eq(1)
    expect(outcomes.count(:existing)).to eq(7)
    expect(@store.read_json(path, kind: :submission)).to eq(submission)
  end

  it 'returns a verified open artifact that remains streamable after unlock and unlink' do
    job_dir = File.join(@root, job_id)
    FileUtils.mkdir_p(File.join(job_dir, 'reports'))
    readiness['artifacts'].each { |type, entry| File.write(File.join(job_dir, entry['path']), type) }
    opened = @store.with_job(job_id) { @store.open_artifact(job_dir, readiness, 'json') }
    begin
      File.unlink(File.join(job_dir, 'reports/json'))
      expect(opened.read).to eq('json')
    ensure
      opened.close
    end
    expect { @store.open_artifact(job_dir, readiness, 'xml') }.to raise_error(contract::InvalidRecord)
  end

  it 'rejects missing, changed, linked or wrong-job saved artifacts instead of regenerating' do
    job_dir = File.join(@root, job_id)
    FileUtils.mkdir_p(File.join(job_dir, 'reports'))
    File.write(File.join(job_dir, 'reports/json'), 'changed')
    @store.with_job(job_id) do
      expect { @store.open_artifact(job_dir, readiness, 'json') }.to raise_error(contract::InvalidRecord)
      expect { @store.open_artifact(job_dir, readiness, 'xml') }.to raise_error(Errno::ENOENT)
      File.unlink(File.join(job_dir, 'reports/json'))
      File.symlink(File.join(@control, 'admission.lock'), File.join(job_dir, 'reports/json'))
      expect { @store.open_artifact(job_dir, readiness, 'json') }.to raise_error(SystemCallError)
    end
    other = copy(readiness).merge('job_id' => snapshot_id)
    @store.with_job(job_id) do
      expect { @store.open_artifact(job_dir, other, 'json') }.to raise_error(contract::InvalidRecord)
    end
  end

  if ENV['BLASTCORE_FIXTURE_ROOT']
    {
      'SessionReleaseMap/v1.json' => :session_map,
      'Submission/v2.json' => :submission,
      'ArtifactReadiness/v2.json' => :readiness,
      'JobRunState/v1.json' => :state,
      'CommittedSnapshot/v1.json' => :committed
    }.each do |relative, kind|
      it "accepts the shared golden fixture #{relative} without rewriting it" do
        fixture = File.binread(File.join(ENV.fetch('BLASTCORE_FIXTURE_ROOT'), relative))
        value = contract.parse_json(fixture)
        expect(contract.validate(value, kind)).to eq(JSON.parse(fixture))
      end
    end
  end
end
