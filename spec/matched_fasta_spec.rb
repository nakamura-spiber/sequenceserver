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
    Dir.mktmpdir do |root|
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
    output = "N/A\tfirst\tfirst\tFirst title\tACDEFG\n" +
             "N/A\tfirst\tfirst\tMerged title\tACDEFG\n" +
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
    saved = retriever.sequences.map { |sequence| sequence.fasta + "\n" }.join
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
end
