require "../utils/char_offsets"
require "./zig_callee_extractor"

module Noir
  # Character positions are shared by the original text and both masked
  # views. Only the code view contributes delimiters and lexical scopes.
  class ZigSourceIndex
    getter text : String
    getter text_offsets : CharOffsets { CharOffsets.new(@text) }
    getter code : String
    getter chars : Array(Char)
    getter line_starts : Array(Int32)
    getter pairs = {} of Int32 => Int32
    getter tests : Array(ZigCalleeExtractor::TestBlockRange) { ZigCalleeExtractor.test_block_ranges(@code, @pairs) }
    @scopes = [] of Tuple(Int32, Int32)
    @parents = {} of Int32 => Int32

    def initialize(source : String)
      views = ZigCalleeExtractor.prepare(source)
      @text = views[:comments]
      @code = views[:non_code]
      @chars = views[:non_code_chars]
      @line_starts = views[:line_starts]
      stack = [] of Int32
      scope = -1
      @chars.each_with_index do |ch, i|
        case ch
        when '{', '(', '['
          stack << i
          if ch == '{'
            @parents[i] = scope
            scope = i
            @scopes << {i, scope}
          end
        when '}', ')', ']'
          open = stack.last? || next
          next unless (ch == '}' && @chars[open] == '{') || (ch == ')' && @chars[open] == '(') || (ch == ']' && @chars[open] == '[')
          @pairs[stack.pop] = i
          if ch == '}'
            scope = @parents[open]
            @scopes << {i, scope}
          end
        end
      end
    end

    def in_test?(pos : Int32) : Bool
      ZigCalleeExtractor.in_test_block?(pos, tests)
    end

    def each_runtime_match(pattern : Regex, &)
      @code.scan(pattern) do |match|
        yield match unless in_test?(match.begin(0))
      end
    end

    def line_at(pos : Int32) : Int32
      ZigCalleeExtractor.line_at(@line_starts, pos)
    end

    def functions(path : String)
      ZigCalleeExtractor.function_table_from(@chars, path, @line_starts, @pairs, @code)
    end

    def scope_at(pos : Int32) : Int32
      after = @scopes.bsearch_index { |entry| entry[0] > pos } || @scopes.size
      after.zero? ? -1 : @scopes[after - 1][1]
    end

    def each_scope(pos : Int32, &)
      scope = scope_at(pos)
      loop do
        yield scope
        break if scope == -1
        scope = @parents[scope]
      end
    end

    # Move directly over nested initializers, parameter lists and types.
    def field_names(open : Int32) : Array(String)
      names = [] of String
      finish = @pairs[open]? || return names
      i = open + 1
      first = true
      while i < finish
        ch = @chars[i]
        if ch.whitespace?
          i += 1
          next
        end
        # Quoted field names can contain punctuation (e.g. @"dry-run").
        # Their contents are masked in code, so read just this identifier
        # from the matching position in the literal-preserving view.
        if first && ch == '@'
          if quoted = text_offsets.match(/\G@"([^"\\\n]+)"\s*:/, i)
            names << quoted[1]
          end
        end
        if first && (ch.ascii_letter? || ch == '_')
          start = i
          i += 1
          while i < finish && (@chars[i].ascii_alphanumeric? || @chars[i] == '_')
            i += 1
          end
          stop = i
          while i < finish && @chars[i].whitespace?
            i += 1
          end
          names << @chars[start...stop].join if i < finish && @chars[i] == ':'
          first = false
          next
        end
        first = ch == ',' || ch == ';'
        i = (@pairs[i]? || i) + 1
      end
      names
    end
  end
end
