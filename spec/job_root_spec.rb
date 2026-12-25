# frozen_string_literal: true

require 'spec_helper'
require 'rack/test'

RSpec.describe 'Trusted job storage' do
  include Rack::Test::Methods

  let(:app) { SequenceServer }
  let(:contract) { SequenceServer::Consistency }
  let(:disk) { File.join(@root, 'disk') }
  let(:link) { File.join(@root, 'linked') }
  let(:xml) { File.join(__dir__, 'dotdir/blast_2.9.0/blastn_nohits/BLASTN_NO_HITS_XML_2.9.0.xml') }

  around do |example|
    Dir.mktmpdir('job-root-', File.realpath(Dir.tmpdir)) do |root|
      @root = root
      example.run
    end
  end

  before do
    Dir.mkdir(disk)
    File.symlink(disk, link)
    allow(SequenceServer).to receive(:config).and_return(frame_options: nil)
  end

  it 'can lock, write, load, download and expire standalone jobs under a linked root' do
    stub_const('SequenceServer::DOTDIR', link)
    store = contract::Store.standalone(link)
    allow(contract).to receive(:store).and_return(store)
    store.with_job(SecureRandom.uuid) { store.atomic_write(File.join(link, 'example'), 'ok') }
    expect(File.read(File.join(disk, 'example'))).to eq('ok')
    job = SequenceServer::BLAST::Job.new(xml: xml)
    expect(job.dir).to eq(File.join(disk, job.id))
    get "/#{job.id}.json"
    expect(last_response.status).to eq(200)
    get "/download/#{job.id}.xml"
    expect(last_response.body).to eq(File.binread(xml))
    expect(SequenceServer::JobRemover.new(0, start_thread: false).cleanup).to eq(1)
    expect(File).not_to exist(job.dir)
  end

  it 'creates a missing job directory under a symlinked home and keeps using the resolved location' do
    root = File.join(link, 'new-home', '.sequenceserver')
    stub_const('SequenceServer::DOTDIR', root)
    store = contract::Store.standalone(root)
    allow(contract).to receive(:store).and_return(store)
    job = SequenceServer::Job.new
    File.unlink(link)
    File.symlink(@root, link)
    expect(SequenceServer::Job.fetch(job.id).dir).to eq(File.join(disk, 'new-home', '.sequenceserver', job.id))
    store.atomic_write(File.join(root, 'example'), 'pinned')
    expect(File.read(File.join(disk, 'new-home', '.sequenceserver', 'example'))).to eq('pinned')
  end

  it 'uses the resolved root for managed metadata and leaves worker locks separate' do
    stub_const('SequenceServer::DOTDIR', link)
    store = contract::Store.new(control_root: @root, lock_root: @root)
    allow(contract).to receive(:store).and_return(store)
    job = SequenceServer::Job.new
    expect(job.dir).to eq(File.join(disk, job.id))
    expect(File).to exist(File.join(@root, "#{job.id}.lock"))
    expect(store.read_json(File.join(link, job.id, contract::STATE_FILE), kind: :state)['job_id']).to eq(job.id)
  end

  it 'continues to reject linked directories below the trusted root' do
    store = contract::Store.standalone(link)
    File.symlink(@root, File.join(disk, 'child'))
    expect { store.atomic_write(File.join(link, 'child', 'example'), 'bad') }.to raise_error(contract::InvalidRecord)
    expect(File).not_to exist(File.join(@root, 'example'))
    File.symlink(@root, File.join(disk, '.locks'))
    expect { store.with_job(SecureRandom.uuid) {} }.to raise_error(contract::InvalidRecord)
  end

  it 'does not load a job through a symlink below the configured directory' do
    allow(contract).to receive(:store).and_return(contract::Store.standalone(link))
    job = SequenceServer::Job.new
    moved = File.join(@root, 'moved')
    File.rename(job.dir, moved)
    File.symlink(moved, job.dir)
    expect(SequenceServer::Job.fetch(job.id)).to be_nil
  end
end
