require "./perl_callee_extractor"
require "../utils/char_offsets"

module Noir
  # Source character offsets match PerlCalleeExtractor, including in UTF-8
  # files. All separators are read from the literal-free view.
  class PerlSourceIndex
    # Match the original arguments but check the receiver or arrow in
    # the literal-free view. Perl offsets count characters in both views.
    class Expression
      getter code : String { PerlCalleeExtractor.strip_non_code(@text) }
      private getter chars : Array(Char) { code.chars }

      def initialize(@text : String)
      end

      def each_match(pattern : Regex, &)
        @text.scan(pattern) do |match|
          next if chars[match.begin(0)].whitespace?
          yield match
        end
      end

      def match(pattern : Regex) : Regex::MatchData?
        each_match(pattern) { |match| return match }
        nil
      end
    end

    record Statement, text : String, start : Int32, row : Int32, depth : Int32
    getter statements = [] of Statement
    getter ends = {} of Int32 => Int32
    @source : CharOffsets
    @blocks = [] of Int32

    BLOCK = /(?:\bsub\b|\A\s*(?:BEGIN|END|if|else|elsif|unless|while|for|foreach|given|when)\b)/

    def initialize(cleaned : String)
      @source = CharOffsets.new(cleaned)
      mask = CharOffsets.new(PerlCalleeExtractor.strip_non_code(cleaned))
      braces = [] of Bool
      start = depth = 0
      mask.chars.each_with_index do |ch, i|
        case ch
        when '(', '['
          depth += 1
        when ')', ']'
          depth -= 1 if depth > 0
        when '{'
          block = depth.zero? && (braces.empty? || braces.last) && mask.slice(start, i).matches?(BLOCK)
          braces << block
          next unless block
          append(start, i + 1)
          @blocks << @statements.size - 1
          start = i + 1
        when '}'
          next unless braces.pop?
          append(start, i)
          @ends[@blocks.pop] = @statements.size
          append(i, i + 1)
          start = i + 1
        when ';'
          next unless depth.zero? && (braces.empty? || braces.last)
          append(start, i + 1)
          start = i + 1
        end
      end
      append(start, mask.chars.size)
    end

    private def append(start : Int32, finish : Int32)
      while start < finish && @source.chars[start].whitespace?
        start += 1
      end
      return if start == finish
      text = @source.slice(start, finish).tr("\r\n", "  ")
      @statements << Statement.new(text, start, @source.line(start), @blocks.size)
    end
  end
end
