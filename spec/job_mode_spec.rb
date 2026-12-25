# frozen_string_literal: true

require 'spec_helper'

module SequenceServer
  RSpec.describe 'Job modes' do
    let(:root) { File.join(DOTDIR, 'runtime') }
    let(:job) { Job.new }

    before do
      stub_const('SequenceServer::DOTDIR', root)
      allow(Consistency).to receive(:store).and_return(Consistency::Store.standalone(root))
    end

    after do
      FileUtils.remove_entry(root) if File.directory?(root)
    end

    it 'works locally without a controller and expires jobs after the upstream lifetime' do
      expect(Consistency).not_to be_managed
      expect(Consistency.store.lock_root).to start_with(root)
      job.send(:done!, 0)
      expect(File).not_to exist(File.join(job.dir, '.blast'))
      expect(Job.fetch(job.id)).to be_done
      locks = Consistency.store.lock_root
      expect(Dir.children(locks).size).to eq(1)
      cleanup = JobRemover.new(start_thread: false)
      expect(cleanup.cleanup(now: job.completed_at + 29 * 86_400)).to eq(0)
      expect(Dir.children(locks).size).to eq(1)
      expect(cleanup.cleanup(now: job.completed_at + 30 * 86_400)).to eq(1)
      expect(Job.fetch(job.id)).to be_nil
      expect(Dir.children(locks)).to be_empty
    end

    it 'keeps finished jobs with infinite retention and ignores worker snapshots' do
      job.send(:done!, 0)
      expect(JobRemover.new('Infinity', start_thread: false).cleanup).to eq(0)
      FileUtils.mkdir_p(File.join(job.dir, '.blast'))
      expect(Job.fetch(job.id)).to be_nil
      JobRemover.new(0, start_thread: false).cleanup
      expect(File).to be_directory(job.dir)
    end

    it 'warns at startup and declines managed submissions when worker files are missing' do
      managed = Consistency::Store.new(control_root: File.join(root, 'control'), lock_root: File.join(root, 'locks'))
      allow(Consistency).to receive(:store).and_return(managed)
      allow(BLAST::Job).to receive(:validate_params!)
      expect(SequenceServer.logger).to receive(:warn).with(/Managed job control/)
      managed.check_worker_files(SequenceServer.logger)
      expect { Job.create({}) }.to raise_error(Consistency::AdmissionClosed)
      expect(File).not_to exist(root)
    end

    it 'keeps upstream search options available locally and the managed allowlist strict' do
      options = '-num_alignments 1'
      parser = BLAST::Job.allocate
      expect(parser.send(:parse_options, 'blastp', options)).to eq(%w[-num_alignments 1])
      allow(Consistency).to receive(:store).and_return(Consistency::Store.new)
      expect { parser.send(:parse_options, 'blastp', options) }.to raise_error(InputError)
    end
  end
end
