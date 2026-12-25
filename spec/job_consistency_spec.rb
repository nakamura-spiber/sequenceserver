# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'stringio'
require 'sequenceserver/job'
require 'sequenceserver/job_remover'
require 'sequenceserver/mark_unfinished'

module SequenceServer
  # No external command is needed for the metadata/locking state machine.
  class ConsistencyFixtureJob < Job
    def initialize(params = {})
      super(params) do
        @query = params.fetch(:sequence, '>synthetic private fixture')
        @qfile = store('query.fa', @query)
      end
    end

    attr_reader :qfile

    def production_submission
      {
        'schema_version' => 2, 'job_id' => id,
        'submitted_at' => submitted_at.utc.iso8601(9), 'program' => 'blastp',
        'databases' => Consistency.store.database_uses(['/db/fixture/fixture']),
        'origin' => 'production', 'query_sha256' => Digest::SHA256.hexdigest(@query),
        'parameters' => ['-evalue', '0.05']
      }
    end

    def command
      ['fixture']
    end
  end
end

RSpec.describe 'consistent job metadata and cleanup' do
  let(:job_class) { SequenceServer::ConsistencyFixtureJob }
  let(:contract) { SequenceServer::Consistency }
  let(:params) { { databases: ['fixture-db'], sequence: '>fixture
ACDEFGHIKLMNPQRSTVWY' } }
  let(:now) { Time.utc(2027, 1, 1) }

  before do
      @root = Dir.mktmpdir('job-consistency-', File.realpath(Dir.tmpdir))
      root = @root
      @jobs = File.join(root, 'jobs')
      @control = File.join(root, 'control')
      @locks = File.join(root, 'locks')
      FileUtils.mkdir_p([@jobs, @control, @locks])
      File.write(File.join(@control, 'admission.lock'), '')
      File.write(File.join(@control, 'admission'), 'open')
      @previous_store = contract.store
      @store = contract::Store.new(control_root: @control, lock_root: @locks)
      contract.store = @store
      stub_const('SequenceServer::DOTDIR', @jobs)
      @store.atomic_json(
        File.join(@control, 'releases.json'),
        { 'schema_version' => 1,
          'provenance_id' => '00000000-0000-4000-8000-000000000001',
          'databases' => { '/db/fixture/fixture' => 'fixture:test:aaaaaaaaaaaaaaaa' } },
        kind: :session_map
      )
      allow(SequenceServer::BLAST::Job).to receive(:validate_params!) { |value| value }
      allow(SequenceServer::BLAST::Job).to receive(:new) { |value| job_class.new(value) }
      allow(SequenceServer::Database).to receive(:[]).with(['fixture-db'])
        .and_return([Struct.new(:name).new('/db/fixture/fixture')])
      allow(SequenceServer::Job).to receive(:enqueue) { |job| job }
      original_classes = SequenceServer::Job.serializable_classes
      allow(SequenceServer::Job).to receive(:serializable_classes)
        .and_return(original_classes + [job_class])
  end

  after do
    contract.store = @previous_store if @previous_store
    FileUtils.remove_entry(@root) if @root && File.directory?(@root)
  end

  def create
    SequenceServer::Job.create(params)
  end

  def state(job)
    @store.read_json(File.join(job.dir, contract::STATE_FILE), kind: :state)
  end

  def commit(job, expiry: '2026-12-31T00:00:00Z', exception: nil)
    snapshot_id = '00000000-0000-4000-8000-000000000003'
    marker = {
      'schema_version' => 1, 'job_id' => job.id, 'snapshot_id' => snapshot_id,
      'snapshot' => {
        'schema_version' => 1,
        'name' => "jobs/#{job.id}/snapshots/#{snapshot_id}/snapshot.json",
        'generation' => 1, 'sha256' => 'a' * 64, 'size' => 100
      }, 'expiry_exception' => exception, 'expires_at' => expiry
    }
    @store.atomic_json(File.join(job.dir, contract::COMMITTED_FILE), marker, kind: :committed)
  end

  it 'validates input before acquiring admission or creating a folder' do
    allow(SequenceServer::BLAST::Job).to receive(:validate_params!)
      .and_raise(SequenceServer::InputError, 'invalid options')
    expect(@store).not_to receive(:with_admission)
    expect { create }.to raise_error(SequenceServer::InputError)
    expect(Dir.children(@jobs)).to be_empty
  end

  it 'fails closed before construction for missing/closed flags or missing release map' do
    path = File.join(@control, 'admission')
    ['closed', 'garbage', ''].each do |flag|
      File.write(path, flag)
      expect { create }.to raise_error(contract::AdmissionClosed)
      expect(Dir.children(@jobs)).to be_empty
    end
    File.unlink(path)
    expect { create }.to raise_error(contract::AdmissionClosed)
    File.write(path, 'open')
    File.unlink(File.join(@control, 'releases.json'))
    expect { create }.to raise_error(contract::AdmissionClosed)
    expect(Dir.children(@jobs)).to be_empty
  end

  it 'publishes complete immutable metadata before enqueue and retains admission until then' do
    expect(SequenceServer::Job).to receive(:enqueue) do |job|
      record = @store.read_json(File.join(job.dir, contract::SUBMISSION_FILE), kind: :submission)
      expect(record['job_id']).to eq(job.id)
      expect(record['query_sha256']).to eq(Digest::SHA256.hexdigest(File.binread(job.qfile)))
      expect(state(job)['state']).to eq('queued')
      File.open(File.join(@control, 'admission.lock'), 'r') do |lock|
        expect(lock.flock(File::LOCK_EX | File::LOCK_NB)).to be(false)
      end
      job
    end
    job = create
    expect(File.binread(File.join(job.dir, 'job.yaml'))).not_to include('.staging-')
    expect(job.qfile).to eq(File.join(job.dir, 'query.fa'))
    expect(Dir.children(@jobs)).to eq([job.id])
    expect(SequenceServer::Job.fetch(job.id).id).to eq(job.id)
  end

  it 'does not publish a canonical folder before its immutable initial record' do
    expect(@store).to receive(:create_json).and_wrap_original do |original, path, record, **options|
      expect(Dir.children(@jobs).reject { |name| name.start_with?('.') }).to be_empty
      original.call(path, record, **options)
    end
    create
  end

  it 'leaves no visible partial folder when initialization fails' do
    allow(@store).to receive(:create_json).and_raise(IOError, 'synthetic initial record failure')
    expect { create }.to raise_error(IOError)
    expect(Dir.children(@jobs)).to be_empty
  end

  [false, true].each do |after_record|
    it "keeps a SIGKILL before canonical publication hidden (record written: #{after_record})" do
      pid = fork do
        allow(@store).to receive(:create_json).and_wrap_original do |original, *arguments, **options|
          original.call(*arguments, **options) if after_record
          Process.kill('KILL', Process.pid)
        end
        create
        exit! 99
      end
      Process.wait(pid)
      expect($?.termsig).to eq(Signal.list.fetch('KILL'))
      expect(Dir.children(@jobs).reject { |name| name.start_with?('.') }).to be_empty
      expect(SequenceServer::Job.all).to be_empty
    end
  end

  it 'keeps complete immutable records if killed immediately after canonical publication' do
    pid = fork do
      allow(File).to receive(:rename).and_wrap_original do |original, source, target|
        result = original.call(source, target)
        if File.basename(source).start_with?('.staging-') && File.dirname(target) == @jobs
          Process.kill('KILL', Process.pid)
        end
        result
      end
      create
      exit! 99
    end
    Process.wait(pid)
    expect($?.termsig).to eq(Signal.list.fetch('KILL'))
    visible = Dir.children(@jobs).reject { |name| name.start_with?('.') }
    expect(visible.size).to eq(1)
    job = SequenceServer::Job.fetch(visible.first)
    record = @store.read_json(File.join(job.dir, contract::SUBMISSION_FILE), kind: :submission)
    expect(record['job_id']).to eq(job.id)
    expect(record['query_sha256']).to eq(Digest::SHA256.hexdigest(File.binread(job.qfile)))
    expect(File.read(File.join(job.dir, 'job.yaml'))).not_to include('.staging-')
    expect(state(job)['state']).to eq('queued')
  end

  it 'does not invent production provenance for a direct legacy fixture constructor' do
    job = job_class.new
    expect(File).not_to exist(File.join(job.dir, contract::SUBMISSION_FILE))
    expect(state(job)['state']).to eq('queued')
  end

  it 'records started_at at execution rather than submission and preserves immutable submission' do
    job = create
    submitted = File.binread(File.join(job.dir, contract::SUBMISSION_FILE))
    inode = File.stat(File.join(job.dir, contract::SUBMISSION_FILE)).ino
    expect(state(job)['started_at']).to be_nil
    allow(SequenceServer).to receive(:config).and_return(bin: nil)
    expect(SequenceServer).to receive(:sys) do
      running = state(job)
      expect(running['state']).to eq('running')
      expect(running['started_at']).not_to be_nil
      expect(running['finished_at']).to be_nil
      expect(Time.iso8601(running['started_at'])).to be >= job.submitted_at
    end
    job.run
    finished = state(job)
    expect(finished['state']).to eq('finished')
    expect(finished['exit_status']).to eq(0)
    expect(finished['started_at']).not_to be_nil
    expect(finished['finished_at']).not_to be_nil
    expect(File.binread(File.join(job.dir, contract::SUBMISSION_FILE))).to eq(submitted)
    expect(File.stat(File.join(job.dir, contract::SUBMISSION_FILE)).ino).to eq(inode)
  end

  it 'retains completed data when a later constructor collides with an existing job ID' do
    original = job_class.new
    previous = File.binread(File.join(original.dir, 'job.yaml'))
    expect { job_class.new(id: original.id) }.to raise_error(Errno::EEXIST)
    expect(File.binread(File.join(original.dir, 'job.yaml'))).to eq(previous)
  end

  it 'rejects an undurable terminal receiver and marks its persisted queued job as failed' do
    job = create
    original_yaml = File.binread(File.join(job.dir, 'job.yaml'))
    allow(@store).to receive(:atomic_write).and_wrap_original do |original, path, *args|
      raise IOError, 'before YAML replacement' if path.end_with?('/job.yaml')

      original.call(path, *args)
    end
    expect { job.send(:done!, 0) }.to raise_error(IOError)
    expect(job.done?).to be(true)
    expect(SequenceServer::Job.fetch(job.id).done?).to be(false)
    expect { job.send(:done!, 0) }.to raise_error(contract::InvalidRecord, /reload/)
    expect(File.binread(File.join(job.dir, 'job.yaml'))).to eq(original_yaml)
    expect(state(job)['state']).to eq('queued')
    allow(@store).to receive(:atomic_write).and_call_original
    job.mark_unfinished!
    expect(SequenceServer::Job.fetch(job.id).exitstatus).to eq(1)
    expect(state(job)['state']).to eq('finished')
    expect(state(job)['exit_status']).to eq(1)
  end

  it 'ignores job.yaml age and configured lifetime without a committed marker' do
    job = create
    job.send(:done!, 0)
    remover = SequenceServer::JobRemover.new(0, start_thread: false)
    expect(remover.cleanup(now: now)).to eq(0)
    expect(File).to exist(job.dir)
  end

  it 'deletes only a finished job with a valid matching committed expiry in the past' do
    job = create
    commit(job)
    remover = SequenceServer::JobRemover.new(0, start_thread: false)
    expect(remover.cleanup(now: now)).to eq(0)
    job.send(:done!, 0)
    expect(remover.cleanup(now: now)).to eq(1)
    expect(File).not_to exist(job.dir)
    expect(File).to exist(File.join(@locks, "#{job.id}.lock"))
  end

  it 'retains future, indefinite and malformed committed records' do
    job = create
    job.send(:done!, 0)
    remover = SequenceServer::JobRemover.new(0, start_thread: false)
    commit(job, expiry: '2027-02-01T00:00:00Z')
    expect(remover.cleanup(now: now)).to eq(0)
    commit(job, expiry: nil, exception: {
      'schema_version' => 1, 'until' => nil, 'reason' => 'D7',
      'decided_by' => 'fixture-owner', 'decision_reference' => 'fixture'
    })
    expect(remover.cleanup(now: now)).to eq(0)
    File.write(File.join(job.dir, contract::COMMITTED_FILE), '{"expires_at":null}')
    expect(remover.cleanup(now: now)).to eq(0)
    expect(File).to exist(job.dir)
  end

  it 'does not block or delete while another process owns the job lock' do
    job = create
    job.send(:done!, 0)
    commit(job)
    read_end, write_end = IO.pipe
    pid = fork do
      read_end.close
      @store.with_job(job.id) do
        write_end.write('locked')
        write_end.close
        sleep 20
      end
      exit! 0
    end
    write_end.close
    begin
      expect(read_end.read(6)).to eq('locked')
      remover = SequenceServer::JobRemover.new(0, start_thread: false)
      expect(remover.cleanup(now: now)).to eq(0)
      expect(File).to exist(job.dir)
    ensure
      read_end.close
      Process.kill('KILL', pid)
      Process.wait(pid)
    end
  end

  it 'marks unfinished jobs once without changing stderr or finished jobs' do
    job = create
    File.write(job.stderr, "Error: synthetic startup marker\n")
    stderr = File.binread(job.stderr)
    output = StringIO.new
    expect(SequenceServer::MarkUnfinished.run([job.id], stderr: output)).to eq(0)
    first = File.binread(File.join(job.dir, 'job.yaml'))
    finished = state(job)
    expect(finished['state']).to eq('finished')
    expect(finished['exit_status']).to eq(1)
    expect(finished['started_at']).to be_nil
    expect(SequenceServer::MarkUnfinished.run([job.id], stderr: output)).to eq(0)
    expect(File.binread(File.join(job.dir, 'job.yaml'))).to eq(first)
    expect(File.binread(job.stderr)).to eq(stderr)
    expect(output.string).to eq('')
  end

  it 'reports missing jobs and lock failures without dumping private errors' do
    output = StringIO.new
    id = '00000000-0000-4000-8000-000000000009'
    expect(SequenceServer::MarkUnfinished.run([id], stderr: output)).to eq(1)
    expect(output.string).not_to include(id)
    job = create
    allow(@store).to receive(:with_job).with(job.id, timeout: 60)
      .and_raise(contract::LockTimeout, 'synthetic-private-canary')
    output = StringIO.new
    expect(SequenceServer::MarkUnfinished.run([job.id], stderr: output)).to eq(1)
    expect(output.string).not_to include('synthetic-private-canary')
  end

  it 'refuses to mark a different job identified by misplaced YAML in either recovery mode' do
    first = create
    second = create
    initial_recovery(second)
    FileUtils.cp(File.join(second.dir, 'job.yaml'), File.join(first.dir, 'job.yaml'))
    before = [first, second].map { |job| [File.binread(File.join(job.dir, 'job.yaml')), state(job)] }

    [[first.id], ['--initial-snapshots', first.id]].each do |args|
      expect(SequenceServer::MarkUnfinished.run(args, stderr: StringIO.new)).to eq(1)
      expect([first, second].map { |job| [File.binread(File.join(job.dir, 'job.yaml')), state(job)] }).to eq(before)
    end
  end

  def initial_recovery(job, marked_at: '2027-01-01T00:00:00Z')
    record = {
      'schema_version' => 1, 'job_id' => job.id,
      'snapshot' => { 'schema_version' => 1,
        'name' => "jobs/#{job.id}/snapshots/00000000-0000-4000-8000-000000000003/snapshot.json",
        'generation' => 3, 'size' => 100, 'sha256' => 'a' * 64 },
      'restored_yaml_sha256' => Digest::SHA256.file(File.join(job.dir, 'job.yaml')).hexdigest,
      'marked_at' => marked_at
    }
    @store.atomic_json(File.join(job.dir, contract::INITIAL_RECOVERY_FILE), record,
                       kind: :initial_recovery)
    record
  end

  [nil, 0].each do |previous_exit|
    it "recovers explicit initial-only exit #{previous_exit.inspect} at a stable marking time" do
      job = create
      job.send(:done!, previous_exit) unless previous_exit.nil?
      initial_recovery(job)
      query = File.binread(File.join(job.dir, 'query.fa'))
      submission = File.binread(File.join(job.dir, contract::SUBMISSION_FILE))
      args = ['--initial-snapshots', job.id]
      expect(SequenceServer::MarkUnfinished.run(args, stderr: StringIO.new)).to eq(0)
      recovered = SequenceServer::Job.fetch(job.id)
      expect(recovered.exitstatus).to eq(1)
      expect(recovered.completed_at).to eq(Time.utc(2027, 1, 1))
      yaml = File.binread(File.join(job.dir, 'job.yaml'))
      expect(SequenceServer::MarkUnfinished.run(args, stderr: StringIO.new)).to eq(0)
      expect(File.binread(File.join(job.dir, 'job.yaml'))).to eq(yaml)
      expect(File.binread(File.join(job.dir, 'query.fa'))).to eq(query)
      expect(File.binread(File.join(job.dir, contract::SUBMISSION_FILE))).to eq(submission)
      expect(state(job)['exit_status']).to eq(1)
    end
  end

  it 'repairs recovery state after YAML publication fails before run-state publication' do
    job = create
    job.send(:done!, 0)
    initial_recovery(job)
    injected = false
    allow(@store).to receive(:atomic_json).and_wrap_original do |original, path, record, **keywords|
      if keywords[:kind] == :state && record['exit_status'] == 1 && !injected
        injected = true
        raise IOError, 'private injected interruption'
      end
      original.call(path, record, **keywords)
    end
    args = ['--initial-snapshots', job.id]
    output = StringIO.new
    expect(SequenceServer::MarkUnfinished.run(args, stderr: output)).to eq(1)
    expect(output.string).not_to include('private injected interruption')
    yaml = File.binread(File.join(job.dir, 'job.yaml'))
    expect(SequenceServer::MarkUnfinished.run(args, stderr: StringIO.new)).to eq(0)
    expect(File.binread(File.join(job.dir, 'job.yaml'))).to eq(yaml)
    expect(state(job)['exit_status']).to eq(1)
    expect(SequenceServer::Job.fetch(job.id).completed_at).to eq(Time.utc(2027, 1, 1))
  end

  it 'refuses changed marked YAML even if the exit status and failure time still match' do
    job = create
    initial_recovery(job)
    args = ['--initial-snapshots', job.id]
    queued = state(job)
    expect(SequenceServer::MarkUnfinished.run(args)).to eq(0)
    marked = SequenceServer::Job.fetch(job.id)
    marked.instance_variable_set(:@submitted_at, marked.submitted_at - 3600)
    path = File.join(job.dir, 'job.yaml')
    changed = marked.to_yaml
    @store.atomic_write(path, changed)
    @store.atomic_json(File.join(job.dir, contract::STATE_FILE), queued, kind: :state)

    expect(SequenceServer::MarkUnfinished.run(args, stderr: StringIO.new)).to eq(1)
    expect(File.binread(path)).to eq(changed)
    expect(state(job)).to eq(queued)
  end

  it 'binds a retry to the recovery record that authorized the original write' do
    job = create
    record = initial_recovery(job)
    args = ['--initial-snapshots', job.id]
    expect(SequenceServer::MarkUnfinished.run(args)).to eq(0)
    record['snapshot']['generation'] += 1
    @store.atomic_json(File.join(job.dir, contract::INITIAL_RECOVERY_FILE), record, kind: :initial_recovery)
    expect(SequenceServer::MarkUnfinished.run(args, stderr: StringIO.new)).to eq(1)
  end

  it 'can retry if publishing the expected digest was interrupted before YAML replacement' do
    job = create
    initial_recovery(job)
    args = ['--initial-snapshots', job.id]
    allow(@store).to receive(:atomic_json).and_wrap_original do |original, path, record, **options|
      raise IOError, 'interrupted write' if options[:kind] == :initial_recovery_result

      original.call(path, record, **options)
    end
    expect(SequenceServer::MarkUnfinished.run(args, stderr: StringIO.new)).to eq(1)
    expect(SequenceServer::Job.fetch(job.id)).not_to be_done
    allow(@store).to receive(:atomic_json).and_call_original
    expect(SequenceServer::MarkUnfinished.run(args)).to eq(0)
    expect(state(job)['exit_status']).to eq(1)
  end

  it 'refuses to infer a prior recovery from just a matching exit status and timestamp' do
    job = create
    initial_recovery(job)
    args = ['--initial-snapshots', job.id]
    expect(SequenceServer::MarkUnfinished.run(args)).to eq(0)
    File.unlink(File.join(job.dir, contract::INITIAL_RECOVERY_RESULT_FILE))
    expect(SequenceServer::MarkUnfinished.run(args, stderr: StringIO.new)).to eq(1)
  end

  it 'refuses a changed restored YAML or an ordinary committed final job' do
    job = create
    job.send(:done!, 0)
    initial_recovery(job)
    yaml_path = File.join(job.dir, 'job.yaml')
    File.open(yaml_path, 'a') { |file| file.write("\n# changed\n") }
    before = File.binread(yaml_path)
    expect(SequenceServer::MarkUnfinished.run(['--initial-snapshots', job.id],
                                             stderr: StringIO.new)).to eq(1)
    expect(File.binread(yaml_path)).to eq(before)
    initial_recovery(job)
    commit(job)
    expect(SequenceServer::MarkUnfinished.run(['--initial-snapshots', job.id],
                                             stderr: StringIO.new)).to eq(1)
    expect(File.binread(yaml_path)).to eq(before)
  end

  it 'repairs a finished legacy job without a metadata directory and leaves its YAML unchanged' do
    allow(SequenceServer).to receive(:config).and_return(bin: nil, num_threads: 1, num_jobs: 1)
    job = job_class.new(params)
    allow(job).to receive(:sys).and_return(['', ''])
    job.run
    yaml_path = File.join(job.dir, 'job.yaml')
    yaml_before = File.binread(yaml_path)
    FileUtils.remove_entry(File.join(job.dir, '.blast'))

    expect(SequenceServer::MarkUnfinished.run([job.id], stderr: StringIO.new)).to eq(0)
    expect(File.binread(yaml_path)).to eq(yaml_before)
    expect(state(job)['state']).to eq('finished')
    expect(state(job)['exit_status']).to eq(0)
    expect(File.stat(File.join(job.dir, '.blast')).mode & 0o777).to eq(0o700)
    state_path = File.join(job.dir, contract::STATE_FILE)
    before = File.stat(state_path)
    expect(SequenceServer::MarkUnfinished.run([job.id], stderr: StringIO.new)).to eq(0)
    expect(File.stat(state_path).ino).to eq(before.ino)
    expect(File.stat(state_path).mtime).to eq(before.mtime)
    expect(File.binread(yaml_path)).to eq(yaml_before)
  end

  it 'repairs state after a crash between finished YAML and state publication without altering the outcome' do
    allow(SequenceServer).to receive(:config).and_return(bin: nil, num_threads: 1, num_jobs: 1)
    job = SequenceServer::Job.create(params)
    allow(job).to receive(:sys).and_return(['', ''])
    injected = false
    allow(@store).to receive(:atomic_json).and_wrap_original do |original, path, record, **keywords|
      if keywords[:kind] == :state && record['state'] == 'finished' && !injected
        injected = true
        raise IOError, 'injected state publication failure'
      end
      original.call(path, record, **keywords)
    end
    expect { job.run }.to raise_error(IOError)
    yaml_path = File.join(job.dir, 'job.yaml')
    state_path = File.join(job.dir, '.blast', 'state.json')
    yaml_before = File.binread(yaml_path)
    expect(SequenceServer::Job.fetch(job.id)).to be_done
    expect(JSON.parse(File.read(state_path))['state']).to eq('running')

    # Launch a new interpreter: recovery must not rely on in-memory Job state.
    script = <<~'RECOVERY'
      require 'sequenceserver'
      require 'sequenceserver/mark_unfinished'
      module SequenceServer
        class ConsistencyFixtureJob < Job; end
      end
      SequenceServer.send(:remove_const, :DOTDIR)
      SequenceServer.const_set(:DOTDIR, ARGV[1])
      SequenceServer::Consistency.store = SequenceServer::Consistency::Store.new(
        control_root: ARGV[2], lock_root: ARGV[3])
      original = SequenceServer::Job.method(:serializable_classes)
      SequenceServer::Job.define_singleton_method(:serializable_classes) do
        original.call + [SequenceServer::ConsistencyFixtureJob]
      end
      exit SequenceServer::MarkUnfinished.run([ARGV[0]])
    RECOVERY
    expect(system(RbConfig.ruby, '-Ilib', '-e', script,
                  job.id, @jobs, @control, @locks)).to eq(true)
    repaired = JSON.parse(File.read(state_path))
    expect(repaired['state']).to eq('finished')
    expect(repaired['exit_status']).to eq(0)
    expect(File.binread(yaml_path)).to eq(yaml_before)
    state_before = File.stat(state_path)
    expect(SequenceServer::MarkUnfinished.run([job.id], stderr: StringIO.new)).to eq(0)
    expect(File.stat(state_path).ino).to eq(state_before.ino)
    expect(File.stat(state_path).mtime).to eq(state_before.mtime)
  end

end
