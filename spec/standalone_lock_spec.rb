# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Standalone job lock lifecycle' do
  let(:store) { SequenceServer::Consistency::Store.standalone(@root) }
  let(:job) { SequenceServer::Job.new }
  let(:lock_path) { Dir[File.join(store.lock_root, '*.lock')].fetch(0) }
  let(:exclusive) { File::LOCK_EX | File::LOCK_NB }

  around do |example|
    Dir.mktmpdir('standalone-lock-', File.realpath(Dir.tmpdir)) do |root|
      @root = root
      example.run
    end
  end

  before do
    allow(SequenceServer::Consistency).to receive(:store).and_return(store)
    job
  end

  it 'retires the file only after the outermost critical section has finished' do
    store.with_job(job.id) do
      SequenceServer::Job.delete(job.id)
      expect(File).not_to exist(job.dir)
      File.open(lock_path, File::RDWR) { |probe| expect(probe.flock(exclusive)).to be(false) }
    end
    expect(File).not_to exist(lock_path)
    SequenceServer::Job.delete(job.id)
    expect(Dir.children(store.lock_root)).to be_empty
  end

  it 'keeps the lock for a job whose directory could not be removed' do
    inode = File.stat(lock_path).ino
    allow(FileUtils).to receive(:rm_r).with(job.dir).and_raise(Errno::EACCES)
    expect { SequenceServer::Job.delete(job.id) }.to raise_error(Errno::EACCES)
    expect(File.stat(lock_path).ino).to eq(inode)
    expect(SequenceServer::Job.fetch(job.id)).not_to be_nil
  end

  it 'runs the protected operation once and propagates its exceptions outside the retry loop' do
    calls = 0
    expect do
      store.with_job(job.id) do
        calls += 1
        fail StopIteration, 'finished'
      end
    end.to raise_error(StopIteration, 'finished')
    expect(calls).to eq(1)
    expect(store.with_job(job.id, timeout: 0) { :ready }).to eq(:ready)
  end

  it 'reopens a removed lock before yielding to a waiter' do
    File.open(lock_path, File::RDWR) do |old|
      old.flock(File::LOCK_EX)
      expect(store).to receive(:sleep).once do
        File.unlink(lock_path)
        old.flock(File::LOCK_UN)
      end
      store.with_job(job.id) do
        expect(File).to exist(lock_path)
        File.open(lock_path, File::RDWR) { |probe| expect(probe.flock(exclusive)).to be(false) }
      end
    end
  end

  it 'waits on the replacement inode if another caller recreated the lock' do
    File.open(lock_path, File::RDWR) do |old|
      File.open(File.join(@root, 'replacement'), 'w') do |replacement|
        old.flock(File::LOCK_EX)
        replacement.flock(File::LOCK_EX)
        waits = 0
        allow(store).to receive(:sleep) do
          waits += 1
          if waits == 1
            File.rename(replacement.path, lock_path)
            old.flock(File::LOCK_UN)
          else
            replacement.flock(File::LOCK_UN)
          end
        end
        store.with_job(job.id, timeout: 1) do
          expect(waits).to eq(2)
          expect(replacement.flock(exclusive)).to be(false)
        end
        expect(replacement.flock(exclusive)).to eq(0)
      end
    end
  end
end
