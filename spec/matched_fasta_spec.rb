require 'spec_helper'
require 'stringio'
require 'tmpdir'
require 'sequenceserver/matched_fasta'

RSpec.describe SequenceServer::MatchedFasta do
  it 'selects from saved original records in requested order without changing sequence bytes' do
    file = StringIO.new(">first Original release\nACDEFG\n>second Other title\nHIKLMN\n")
    records = described_class.select(file, %w[second first])
    expect(records.map { |x| x[:id] }).to eq(%w[second first])
    expect(described_class.fasta(records)).to eq(
      ">second Other title\nHIKLMN\n>first Original release\nACDEFG\n"
    )
    expect(file).to be_closed
  end

  it 'rejects missing/ambiguous identifiers and non-FASTA data instead of returning partial data' do
    [
      [">first title\nACDEFG\n", %w[missing]],
      [">first title\nACDEFG\n>first title\nACDEFG\n", %w[first]],
      ["# old error banner\n>first title\nACDEFG\n", %w[first]]
    ].each do |bytes, ids|
      file = StringIO.new(bytes)
      expect { described_class.select(file, ids) }
        .to raise_error(SequenceServer::ArtifactAccess::Unavailable)
      expect(file).to be_closed
    end
  end

  it 'reads a ready legacy FASTA with no current session map or database methods available' do
    Dir.mktmpdir('matched-fasta-', File.realpath(Dir.tmpdir)) do |root|
      contract = SequenceServer::Consistency
      original = contract.store
      FileUtils.mkdir_p([File.join(root, 'control'), File.join(root, 'locks')])
      contract.store = contract::Store.new(control_root: File.join(root, 'control'),
                                           lock_root: File.join(root, 'locks'))
      id = '00000000-0000-4000-8000-000000000002'
      job = Struct.new(:id, :dir).new(id, File.join(root, id))
      FileUtils.mkdir_p(File.join(job.dir, '.blast'))
      ready = { 'schema_version' => 2, 'job_id' => id,
                'ready_at' => '2026-12-06T00:00:00Z',
                'release_ids' => ['legacy:poc:fixture'], 'artifacts' => {} }
      contract::REQUIRED_REPORTS.each do |type|
        bytes = type == 'matched_fasta' ? ">original Prior release\nACDEFG\n" : '{}'
        File.write(File.join(job.dir, type), bytes)
        ready['artifacts'][type] = {
          'schema_version' => 1, 'path' => type,
          'sha256' => Digest::SHA256.hexdigest(bytes)
        }
      end
      contract.store.atomic_json(File.join(job.dir, contract::ARTIFACTS_FILE),
                                 ready, kind: :readiness)
      File.write(File.join(root, 'control', 'releases.json'), 'unavailable')
      expect(SequenceServer::Sequence::Retriever).not_to receive(:new)
      contract.store.with_job(id) do
        records = described_class.select(described_class.open(job), ['original'])
        expect(records.first[:value]).to eq('ACDEFG')
      end
    ensure
      contract.store = original
    end
  end
end

RSpec.describe 'merged sequence retrieval' do
  before do
    allow(SequenceServer).to receive(:config).and_return(bin: nil)
    allow(SequenceServer::Database).to receive(:ids).and_return(['fixture'])
    database = Struct.new(:name, :title).new('/db/fixture', 'Fixture')
    allow(SequenceServer::Database).to receive(:[]).with(['fixture']).and_return([database])
  end

  it 'returns one exact sequence per requested id when native output repeats merged aliases' do
    output = "N/A\tfirst\tfirst\tFirst title\tACDEFG\n" \
             "N/A\tfirst\tfirst\tMerged title\tACDEFG\n" \
             "N/A\tsecond\tsecond\tSecond title\tHIKLMN\n"
    allow(SequenceServer).to receive(:sys).and_return([output, ''])
    retriever = SequenceServer::Sequence::Retriever.new(%w[first second], ['fixture'])
    data = JSON.parse(retriever.to_json)
    expect(data['error_msgs']).to eq([])
    expect(data['sequences'].map { |x| x['id'] }).to eq(%w[first second])
    expect(data['sequences'].map { |x| x['value'] }).to eq(%w[ACDEFG HIKLMN])
  end

  it 'retains explicit lcl report identifiers through generation and saved selection' do
    allow(SequenceServer).to receive(:sys).and_return(["N/A\tlcl|alpha\talpha\tOriginal title\tACDEFG\n", ''])
    retriever = SequenceServer::Sequence::Retriever.new(['lcl|alpha'], ['fixture'])
    saved = retriever.sequences.map { |sequence| "#{sequence.fasta}\n" }.join
    expect(saved).to eq(">lcl|alpha Original title\nACDEFG\n")
    records = SequenceServer::MatchedFasta.select(StringIO.new(saved), ['lcl|alpha'])
    expect(records).to eq([{ id: 'lcl|alpha', title: 'Original title', value: 'ACDEFG' }])
  end

  it 'fails explicitly if the same requested identifier resolves to different sequences' do
    output = "N/A\tfirst\tfirst\tOne\tACDEFG\nN/A\tfirst\tfirst\tTwo\tHIKLMN\n"
    allow(SequenceServer).to receive(:sys).and_return([output, ''])
    expect { SequenceServer::Sequence::Retriever.new(['first'], ['fixture']) }
      .to raise_error(SequenceServer::InputError) { |error| expect(error.more_info).to match(/unavailable or ambiguous/) }
  end

  it 'prefers exact matches and uses accession and GI tokens only as a fallback' do
    output = "42\tref|abc|\tabc\tFirst\tAAA\nN/A\tz\tz\tSecond\tCCC\n"
    allow(SequenceServer).to receive(:sys).and_return([output, ''])
    ids = %w[ref|abc| gi|42|gb|abc| lcl|z ref|abc|]
    sequences = SequenceServer::Sequence::Retriever.new(ids, ['fixture']).sequences
    expect(sequences.map(&:id)).to eq(ids.uniq)
    expect(sequences.map(&:value)).to eq(%w[AAA AAA CCC])
    expect { SequenceServer::Sequence::Retriever.new(['gi|42|gb|z|'], ['fixture']) }
      .to raise_error(SequenceServer::InputError)
  end

  it 'indexes each native identifier once, independent of the number of requested hits' do
    ids = Array.new(250) { |i| "id_#{i}" }
    output = ids.map { |id| "N/A\t#{id}\t#{id}\tTitle\tAAA\n" }.join
    allow(SequenceServer).to receive(:sys).and_return([output, ''])
    calls = 0
    allow(SequenceServer::Sequence).to receive(:new).and_wrap_original do |original, *args|
      original.call(*args).tap do |sequence|
        allow(sequence).to receive(:id).and_wrap_original do |method|
          calls += 1
          method.call
        end
      end
    end
    results = SequenceServer::Sequence::Retriever.new(ids.reverse, ['fixture']).sequences
    expect(results.map(&:seqid)).to eq(ids.reverse)
    expect(calls).to be <= ids.size
  end
end

RSpec.describe 'Selecting hits before a complete FASTA exists' do
  let(:job) { double(id: SecureRandom.uuid, dir: @dir, databases: [double(id: 'fixture')]) }
  let(:path) { File.join(@dir, 'sequenceserver-matched_fasta_report.fa') }
  let(:retriever) { SequenceServer::Sequence::Retriever }

  around do |example|
    Dir.mktmpdir do |dir|
      @dir = dir
      example.run
    end
  end

  before do
    store = SequenceServer::Consistency::Store.new(control_root: @dir, lock_root: @dir, job_root: @dir)
    allow(SequenceServer::Consistency).to receive(:store).and_return(store)
    allow(SequenceServer::ArtifactAccess).to receive(:ensure_generation!).with(job).and_return(true)
    hits = ['good', 'bad id', 'ambiguous'].map { |id| double(id: id) }
    report = double(done?: true, queries: [double(hits: hits)])
    allow(SequenceServer::BLAST::Report).to receive(:new).with(job).and_return(report)
  end

  it 'retrieves only the selected hit and never publishes a partial cache' do
    sequence = SequenceServer::Sequence.new(nil, 'good', 'good', 'Example', 'AAA')
    expect(retriever).to receive(:new).with(['good'], ['fixture']).and_return(double(sequences: [sequence]))
    expect(SequenceServer::MatchedFasta.records(job, ['good'])).to eq([sequence.info])
    expect(File).not_to exist(path)
  end

  it 'reads the report once across repeated selections and still rejects a non-hit' do
    sequence = SequenceServer::Sequence.new(nil, 'good', 'good', 'Example', 'AAA')
    expect(retriever).to receive(:new).with(['good'], ['fixture']).twice.and_return(double(sequences: [sequence]))
    2.times { expect(SequenceServer::MatchedFasta.records(job, ['good'])).to eq([sequence.info]) }
    expect { SequenceServer::MatchedFasta.records(job, ['absent']) }
      .to raise_error(SequenceServer::ArtifactAccess::Unavailable)
    expect(SequenceServer::BLAST::Report).to have_received(:new).with(job).once
    expect(SequenceServer::ArtifactAccess).to have_received(:ensure_generation!).with(job).exactly(3).times
    expect(File).not_to exist(path)
  end

  it 'refuses IDs outside the report before invoking the retriever' do
    expect(retriever).not_to receive(:new)
    expect { SequenceServer::MatchedFasta.records(job, ['absent']) }
      .to raise_error(SequenceServer::ArtifactAccess::Unavailable)
  end

  it 'rebuilds damaged or stale indexes instead of accepting unverified IDs' do
    index = SequenceServer::ReportHitIds.new(job)
    expected = index.fetch
    cache = File.join(@dir, SequenceServer::ReportHitIds::FILENAME)
    record = JSON.parse(File.read(cache))
    record['ids'] << 'absent'
    File.write(cache, JSON.generate(record))
    expect(retriever).not_to receive(:new)
    expect { SequenceServer::MatchedFasta.records(job, ['absent']) }
      .to raise_error(SequenceServer::ArtifactAccess::Unavailable)
    File.write(cache, '{truncated')
    expect(index.fetch).to eq(expected)
    File.write(File.join(@dir, SequenceServer::BLAST::Formatter.filename('xml')), 'updated')
    expect(index.fetch).to eq(expected)
    expect(SequenceServer::BLAST::Report).to have_received(:new).with(job).exactly(4).times
  end

  it 'does not persist a partial index or block selection when the cache cannot be written' do
    allow(SequenceServer::Consistency.store).to receive(:atomic_write).and_raise(Errno::ENOSPC)
    expect(SequenceServer.logger).to receive(:warn).with(/cache report hit IDs/)
    sequence = SequenceServer::Sequence.new(nil, 'good', 'good', 'Example', 'AAA')
    allow(retriever).to receive(:new).and_return(double(sequences: [sequence]))
    expect(SequenceServer::MatchedFasta.records(job, ['good'])).to eq([sequence.info])
    expect(File).not_to exist(File.join(@dir, SequenceServer::ReportHitIds::FILENAME))
  end

  it 'checks the release even on a hit in a warm ID index' do
    SequenceServer::ReportHitIds.new(job).fetch
    allow(SequenceServer::ArtifactAccess).to receive(:ensure_generation!)
      .and_raise(SequenceServer::ArtifactAccess::Unavailable)
    expect(retriever).not_to receive(:new)
    expect { SequenceServer::MatchedFasta.records(job, ['good']) }
      .to raise_error(SequenceServer::ArtifactAccess::Unavailable)
    expect(SequenceServer::BLAST::Report).to have_received(:new).once
  end

  it 'reports an incomplete batch and leaves the complete artifact absent' do
    allow(retriever).to receive(:new).and_raise(SequenceServer::InputError, 'ambiguous')
    expect { SequenceServer::MatchedFasta.open(job) }
      .to raise_error(SequenceServer::ArtifactAccess::Unavailable, /individual hits/)
    expect(File).not_to exist(path)
  end

  it 'checks the release before any selection or generation against the active databases' do
    allow(SequenceServer::ArtifactAccess).to receive(:ensure_generation!)
      .and_raise(SequenceServer::ArtifactAccess::Unavailable)
    expect(retriever).not_to receive(:new)
    expect { SequenceServer::MatchedFasta.records(job, ['good']) }
      .to raise_error(SequenceServer::ArtifactAccess::Unavailable)
  end
end
