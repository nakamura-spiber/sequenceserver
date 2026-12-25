require 'sequenceserver/blast/option_policy'

RSpec.describe SequenceServer::BLAST::OptionPolicy do
  let(:policy) { described_class }
  let(:error) { described_class::InvalidOption }

  it 'preserves a quoted numeric triple as one argument and accepts the protein preset' do
    text = '-seg "12 2.2 2.5" -matrix BLOSUM62 -evalue 0.05 -max_target_seqs 100'
    expect(policy.parse('blastp', text)).to eq(
      ['-seg', '12 2.2 2.5', '-matrix', 'BLOSUM62', '-evalue', '0.05', '-max_target_seqs', '100']
    )
  end

  it 'accepts only typed safe nucleotide and translated settings' do
    expect(policy.parse('blastn', '-strand minus -reward 2 -penalty -3 -perc_identity 100'))
      .to eq(%w[-strand minus -reward 2 -penalty -3 -perc_identity 100])
    expect(policy.parse('blastx', '-query_gencode 1 -max_intron_length -1 -seg yes'))
      .to eq(%w[-query_gencode 1 -max_intron_length -1 -seg yes])
    expect(policy.parse('blastp', '-lcase_masking -soft_masking false -taxids 1,9606'))
      .to eq(%w[-lcase_masking -soft_masking false -taxids 1,9606])
  end

  %w[-remote -entrez_query -out -outfmt -html -import_search_strategy
     -export_search_strategy -subject -subject_loc -query -db -seqidlist
     -negative_seqidlist -gilist -negative_gilist -taxidlist -negative_taxidlist
     -ipglist -negative_ipglist -in_pssm -out_pssm -out_ascii_pssm -in_msa
     -window_masker_db -filtering_db -index_name -use_index -num_threads -mt_mode].each do |option|
    it "refuses application-owned or unsafe #{option}" do
      expect { policy.parse('blastp', "#{option} value") }.to raise_error(error)
    end
  end

  [
    '-evalue 1 -evalue 2', '-evalue', 'bareword', '-matrix UNKNOWN',
    '-evalue 1e400', '-evalue NaN', '-evalue -1', '-evalue 0x1p2',
    '-max_target_seqs 0', '-max_target_seqs 1.2', '-evalue 1;touch',
    '-evalue $(touch marker)', '-evalue 1 | cat', '-seg "12 2.2 2.5',
    '-seg "12 2.2 2.5;whoami"', '-taxids 9606,', '-soft_masking yes'
  ].each do |text|
    it "refuses malformed, duplicate or injected options #{text.inspect}" do
      expect { policy.parse('blastp', text) }.to raise_error(error)
    end
  end

  it 'enforces program-specific options and task values' do
    expect { policy.parse('blastp', '-query_gencode 1') }.to raise_error(error)
    expect { policy.parse('blastx', '-task megablast') }.to raise_error(error)
    expect { policy.parse('blastn', '-matrix BLOSUM62') }.to raise_error(error)
    expect { policy.parse('tblastx', '-task blastx') }.to raise_error(error)
    expect(policy.parse('blastn', '-task megablast -dust "20 64 1"'))
      .to eq(['-task', 'megablast', '-dust', '20 64 1'])
  end
end
