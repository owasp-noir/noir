require "./perl_callee_extractor"
require "./perl_literals"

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
          start = match.begin(0)
          # String#size is cached. Avoid a character array for ASCII masks.
          if code.bytesize == code.size
            next if code.byte_at(start).unsafe_chr.ascii_whitespace?
          else
            next if chars[start].whitespace?
          end
          yield match
        end
      end
    end

    # Only statement boundaries need random access. Keep character offsets
    # for callers and byte positions to slice bodies without scanning
    # from the beginning of a non-ASCII file.
    record Statement, text : String, start : Int32, row : Int32, depth : Int32, byte_start : Int32
    getter statements = [] of Statement
    getter ends = {} of Int32 => Int32
    @source : String
    @extra_bytes = 0
    @row = 1
    # Each block remembers the grouping depth outside its opening brace.
    # A callback can itself be an argument, as in get('/x' => sub { ... }).
    @blocks = [] of Tuple(Int32, Int32)

    SUB_HEAD     = /\G(?<![$@%&:])(?<!->)\bsub\b(?!\s*=>)/
    CONTROL_HEAD = /\G\s*(?:BEGIN|END|if|else|elsif|unless|while|for|foreach|given|when)\b/

    # Return the exact sanitized span, preserving physical newlines for
    # callees. An unbound or incomplete declaration has no body.
    def body(index : Int32) : Tuple(String, Int32)?
      return unless finish = @ends[index]?
      statement = @statements[index]
      start = statement.byte_start + statement.text.bytesize
      # Statement text has flattened line breaks. Recover the physical
      # opening row from just the declaration, without allocating a slice.
      row = statement.row + @source.to_slice[statement.byte_start...start].count('\n'.ord.to_u8)
      {@source.byte_slice(start...@statements[finish].byte_start), row}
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
      @source, code = PerlLiterals.views(cleaned, file: true)
      braces = [] of Bool
      utf = code.valid_encoding? ? Regex::MatchOptions::NO_UTF_CHECK : Regex::MatchOptions::None
      start = depth = 0
      sub_depth = nil
      checked_start = -1
      code.to_slice.each_with_index do |byte, i|
        case byte
        when '('.ord, '['.ord
          depth += 1
        when ')'.ord, ']'.ord
          depth -= 1 if depth > 0
        when 's'.ord
          # The body starts at the same grouping depth as the sub keyword.
          # A signature default such as sub f ($arg = {}) has its own braces.
          next unless (depth.zero? || nested_callbacks) && (braces.empty? || braces.last)
          next unless i + 2 < code.bytesize && code.byte_at(i + 1) == 'u'.ord
          sub_depth = depth if SUB_HEAD.matches_at_byte_index?(code, i, utf)
        when '{'.ord
          block = false
          if braces.empty? || braces.last
            block = sub_depth == depth
            # Check a control keyword once, even for long hash chains.
            if !block && depth.zero? && checked_start != start
              checked_start = start
              block = CONTROL_HEAD.matches_at_byte_index?(code, start, utf)
            end
          end
          braces << block
          next unless block
          append(start, i + 1)
          @blocks << {@statements.size - 1, depth}
          depth = 0
          start = i + 1
          sub_depth = nil
        when '}'.ord
          next unless braces.pop?
          append(start, i)
          opener, depth = @blocks.pop
          @ends[opener] = @statements.size
          append(i, i + 1)
          start = i + 1
          sub_depth = nil
        when ';'.ord
          next unless depth.zero? && (braces.empty? || braces.last)
          append(start, i + 1)
          start = i + 1
          sub_depth = nil
        end
      end
      append(start, code.bytesize)
    end

    # Statement spans are visited in order without gaps. Account for
    # leading whitespace here, before flattening the statement's lines.
    private def append(start : Int32, finish : Int32)
      while start < finish && @source.byte_at(start).unsafe_chr.ascii_whitespace?
        @row += 1 if @source.byte_at(start) == '\n'.ord
        start += 1
      end
      return if start == finish

      row = @row
      offset = start - @extra_bytes
      text = @source.byte_slice(start...finish)
      @extra_bytes += text.bytesize - text.size
      if text.includes?('\n') || text.includes?('\r')
        @row += text.count('\n')
        text = text.tr("\r\n", "  ")
      end
      @statements << Statement.new(text, offset, row, @blocks.size, start)
    end
  end
end
