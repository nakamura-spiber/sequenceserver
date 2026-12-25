# frozen_string_literal: true

require 'spec_helper'
require 'timeout'

RSpec.describe 'Job queue failure handling' do
  let(:pool) { Pool.new(1) }
  let(:job) { SequenceServer::Job.new }
  let(:store) { SequenceServer::Consistency::Store.new(control_root: @root, lock_root: @root) }

  around do |example|
    Dir.mktmpdir('queue-', File.realpath(Dir.tmpdir)) do |root|
      @root = root
      example.run
    end
  end

  before do
    stub_const('SequenceServer::DOTDIR', File.join(@root, 'jobs'))
    allow(SequenceServer::Consistency).to receive(:store).and_return(store)
    allow(SequenceServer::Job).to receive(:pool).and_return(pool)
    allow(SequenceServer).to receive(:config).and_return(bin: nil)
    allow(SequenceServer.logger).to receive(:warn)
    allow(job).to receive(:command).and_return(['fixture'])
  end

  def run_queue
    completed = Queue.new
    SequenceServer::Job.enqueue(job)
    pool.queue { completed << true }
    Timeout.timeout(5) { pool.shutdown }
    expect(completed.size).to eq(1)
    expect(SequenceServer.logger).not_to have_received(:warn).with(/private fixture/)
    SequenceServer::Job.fetch(job.id)
  end

  it 'marks a failed launch and continues processing the queue' do
    allow(job).to receive(:sys).and_raise(Errno::ENOENT, 'private fixture')
    expect(run_queue.exitstatus).to eq(1)
    expect(File).not_to exist(job.stderr)
    error = SequenceServer::BLAST::Error.new(exitstatus: 1, stdout: job.stdout, stderr: job.stderr)
    expect { error.raise! }.to raise_error(SequenceServer::SystemError)
  end

  it 'keeps processing when the lock is still unavailable for the failure update' do
    allow(store).to receive(:with_job).and_raise(SequenceServer::Consistency::LockTimeout, 'private fixture')
    expect(run_queue).not_to be_done
    expect(SequenceServer.logger).to have_received(:warn).with(/recovery/)
  end

  it 'repairs state without overwriting a successfully published outcome' do
    allow(job).to receive(:sys).and_return(['', ''])
    interrupted = false
    allow(store).to receive(:atomic_json).and_wrap_original do |original, path, data, **opts|
      if data['state'] == 'finished' && !interrupted
        interrupted = true
        fail IOError, 'private fixture'
      end
      original.call(path, data, **opts)
    end
    expect(run_queue.exitstatus).to eq(0)
    state = store.read_json(File.join(job.dir, SequenceServer::Consistency::STATE_FILE), kind: :state)
    expect(state['exit_status']).to eq(0)
  end
end
