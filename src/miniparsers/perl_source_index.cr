require "./perl_callee_extractor"
require "./perl_literals"
require "../utils/char_offsets"

module Noir
  # Source character offsets match PerlCalleeExtractor, including in UTF-8
  # files. All separators are read from the literal-free view.
  class PerlSourceIndex
    # Match the original arguments but check the receiver or arrow in
    # the literal-free view. Perl offsets count characters in both views.
    class Expression
      getter code : String { PerlLiterals.views(@text)[1] }
      private getter chars : Array(Char) { code.chars }

      def initialize(@text : String)
      end

      def each_match(pattern : Regex, &)
        @text.scan(pattern) do |match|
          next if chars[match.begin(0)].whitespace?
          yield match
        end
      end
    end

    record Statement, text : String, start : Int32, row : Int32, depth : Int32
    getter statements = [] of Statement
    getter ends = {} of Int32 => Int32
    @source : CharOffsets
    # Each block remembers the grouping depth outside its opening brace.
    # A callback can itself be an argument, as in get('/x' => sub { ... }).
    @blocks = [] of Tuple(Int32, Int32)

    BLOCK = /(?:\bsub\b|\A\s*(?:BEGIN|END|if|else|elsif|unless|while|for|foreach|given|when)\b)/

    # Return the exact sanitized span, preserving physical newlines for
    # callees. An unbound or incomplete declaration has no body.
    def body(index : Int32) : Tuple(String, Int32)?
      return unless finish = @ends[index]?
      statement = @statements[index]
      start = statement.start + statement.text.size
      {@source.slice(start, @statements[finish].start), @source.line(start)}
    end

    def named_subs : Hash(String, Int32)
      names = {} of String => Int32
      @statements.each_with_index do |statement, i|
        next unless @ends.has_key?(i)
        if match = statement.text.match(/\A(?:my\s+|our\s+|state\s+)?sub\s+([A-Za-z_]\w*)\b/)
          names[match[1]] ||= i
        end
      end
      names
    end

    def initialize(cleaned : String, nested_callbacks : Bool = false)
      text, code = PerlLiterals.views(cleaned)
      @source = CharOffsets.new(text)
      mask = CharOffsets.new(code)
      braces = [] of Bool
      start = depth = 0
      mask.content.each_char.with_index do |ch, i|
        case ch
        when '(', '['
          depth += 1
        when ')', ']'
          depth -= 1 if depth > 0
        when '{'
          block = (braces.empty? || braces.last) && (depth.zero? || nested_callbacks) &&
                  mask.slice(start, i).matches?(depth.zero? ? BLOCK : /\bsub\b/)
          braces << block
          next unless block
          append(start, i + 1)
          @blocks << {@statements.size - 1, depth}
          depth = 0
          start = i + 1
        when '}'
          next unless braces.pop?
          append(start, i)
          opener, depth = @blocks.pop
          @ends[opener] = @statements.size
          append(i, i + 1)
          start = i + 1
        when ';'
          next unless depth.zero? && (braces.empty? || braces.last)
          append(start, i + 1)
          start = i + 1
        end
      end
      append(start, mask.content.size)
    end

    private def append(start : Int32, finish : Int32)
      while start < finish && @source.ascii_whitespace?(start)
        start += 1
      end
      return if start == finish
      text = @source.slice(start, finish)
      text = text.tr("\r\n", "  ") if text.includes?('\n') || text.includes?('\r')
      @statements << Statement.new(text, start, @source.line(start), @blocks.size)
    end
  end
end
