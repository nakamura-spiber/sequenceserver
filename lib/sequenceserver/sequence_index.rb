# frozen_string_literal: true

module SequenceServer
  # Each alias points to the first native record, or to an ambiguity marker
  # when the records disagree. Only requested aliases need to be unambiguous.
  class SequenceIndex
    PREFIXES = %w[gi gb ref sp tr lcl gnl emb dbj pir prf].freeze
    AMBIGUOUS = :ambiguous

    def initialize(sequences)
      @sequences = sequences
      @aliases = {}
      @tokens = {}
      sequences.each_with_index { |sequence, index| add(sequence, index) }
    end

    def resolve(requested)
      index = @aliases.fetch(requested.sub(/\Alcl\|/, '')) { resolve_tokens(requested) }
      unless index && index != AMBIGUOUS
        fail InputError, 'One or more requested sequences are unavailable or ambiguous.'
      end

      original = @sequences.fetch(index)
      # Saved records must use the exact report ID, including any lcl| prefix.
      Sequence.new(nil, requested, original.accession, original.title, original.value).tap do |record|
        record.seqid = requested
      end
    end

    private

    def add(sequence, index)
      tokens = [sequence.accession, sequence.gi].compact
      tokens.each { |key| @tokens[key] = combine(@tokens[key], index) }
      [sequence.id, sequence.seqid, *tokens].uniq.each { |key| @aliases[key] = combine(@aliases[key], index) }
    end

    def resolve_tokens(requested)
      keys = requested.split('|') - PREFIXES
      keys.filter_map { |key| @tokens[key] }.reduce { |match, index| combine(match, index) }
    end

    def combine(first, second)
      return second unless first
      return AMBIGUOUS if first == AMBIGUOUS || second == AMBIGUOUS
      return AMBIGUOUS unless @sequences[first].value == @sequences[second].value

      [first, second].min
    end
  end
end
