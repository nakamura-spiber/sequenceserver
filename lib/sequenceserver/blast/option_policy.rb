require 'shellwords'

module SequenceServer
  module BLAST
    # The application owns input/output paths, concurrency and database selection.
    # User/preset options may select search behavior, never files or remote work.
    module OptionPolicy
      class InvalidOption < ArgumentError; end

      PROGRAMS = %w[blastp blastx blastn tblastn tblastx].freeze
      COMMON = {
        '-evalue' => :nonnegative_real, '-max_target_seqs' => :positive_integer,
        '-word_size' => :positive_integer, '-gapopen' => :nonnegative_integer,
        '-gapextend' => :nonnegative_integer, '-max_hsps' => :nonnegative_integer,
        '-culling_limit' => :nonnegative_integer, '-qcov_hsp_perc' => :percentage,
        '-xdrop_ungap' => :nonnegative_real, '-xdrop_gap' => :nonnegative_real,
        '-xdrop_gap_final' => :nonnegative_real, '-window_size' => :nonnegative_integer,
        '-threshold' => :nonnegative_real, '-soft_masking' => :boolean,
        '-lcase_masking' => :flag, '-sum_stats' => :boolean,
        '-taxids' => :taxids, '-negative_taxids' => :taxids
      }.freeze
      PROTEIN = {
        '-matrix' => :matrix, '-comp_based_stats' => :composition, '-seg' => :seg
      }.freeze
      TASKS = {
        'blastp' => %w[blastp blastp-fast blastp-short],
        'blastx' => %w[blastx blastx-fast],
        'blastn' => %w[blastn blastn-short megablast dc-megablast rmblastn],
        'tblastn' => %w[tblastn tblastn-fast], 'tblastx' => []
      }.freeze
      MATRICES = %w[BLOSUM45 BLOSUM50 BLOSUM62 BLOSUM80 BLOSUM90 PAM30 PAM70 PAM250].freeze
      REAL = /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\z/.freeze

      def self.parse(program, text)
        raise InvalidOption, 'Unsupported BLAST program' unless PROGRAMS.include?(program)
        raise InvalidOption, 'Invalid option string' unless text.is_a?(String)

        tokens = Shellwords.split(text)
        rules = COMMON.dup
        rules.merge!(PROTEIN) unless program == 'blastn'
        rules['-query_gencode'] = :positive_integer if %w[blastx tblastx].include?(program)
        rules['-db_gencode'] = :positive_integer if %w[tblastn tblastx].include?(program)
        rules['-max_intron_length'] = :integer if %w[blastx tblastn].include?(program)
        if program == 'blastn'
          rules.merge!('-strand' => :strand, '-reward' => :positive_integer,
                       '-penalty' => :negative_integer, '-perc_identity' => :percentage,
                       '-dust' => :dust)
        elsif %w[blastx tblastx].include?(program)
          rules['-strand'] = :strand
        end
        rules['-task'] = :task unless TASKS.fetch(program).empty?
        result = []
        seen = {}
        until tokens.empty?
          option = tokens.shift
          kind = rules[option]
          unless kind && !seen[option]
            name = option.match?(/\A-[a-z][a-z0-9_]{0,40}\z/) ? " #{option}" : ''
            raise InvalidOption, "Unsupported or duplicate BLAST option#{name}"
          end
          seen[option] = true
          result << option
          next if kind == :flag

          value = tokens.shift
          raise InvalidOption, "Invalid value for #{option}" unless valid?(kind, value, program)

          result << value
        end
        result.freeze
      rescue ArgumentError => error
        raise if error.is_a?(InvalidOption)
        raise InvalidOption, 'Invalid option quoting'
      end

      def self.valid?(kind, value, program)
        return false unless value.is_a?(String)

        case kind
        when :positive_integer then value.match?(/\A\d+\z/) && value.to_i.positive?
        when :nonnegative_integer then value.match?(/\A\d+\z/)
        when :integer then value.match?(/\A-?\d+\z/)
        when :negative_integer then value.match?(/\A-\d+\z/) && value.to_i.negative?
        when :nonnegative_real, :percentage
          return false unless REAL.match?(value)
          number = Float(value)
          number.finite? && number >= 0 && (kind != :percentage || number <= 100)
        when :boolean then %w[true false].include?(value)
        when :taxids then value.match?(/\A[1-9]\d*(?:,[1-9]\d*)*\z/)
        when :matrix then MATRICES.include?(value)
        when :composition then %w[0 1 2 3 D F T].include?(value)
        when :strand then %w[both plus minus].include?(value)
        when :task then TASKS.fetch(program).include?(value)
        when :seg
          %w[yes no].include?(value) ||
            value.match?(/\A[1-9]\d* (?:\d+(?:\.\d*)?|\.\d+) (?:\d+(?:\.\d*)?|\.\d+)\z/)
        when :dust then %w[yes no].include?(value) || value.match?(/\A\d+ \d+ \d+\z/)
        else false
        end
      rescue ArgumentError, RangeError
        false
      end
      private_class_method :valid?
    end
  end
end
