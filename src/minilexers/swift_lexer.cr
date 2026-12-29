require "./masked_lexer"
require "../miniparsers/extraction_result_cache"

module Noir
  # SwiftLexer is a hand-rolled structural masking lexer for Swift source,
  # modelled on `Noir::PhpLexer`, `Noir::CSharpLexer`, and `Noir::ScalaLexer`.
  #
  # Swift routes and brace counting used to be performed line-by-line or with
  # ad-hoc regexes, causing:
  #   * Delimiters (`{`, `}`, `(`, `)`) in string literals and comments to truncate
  #     closures or corrupt group scopes.
  #   * Route-shaped literals in documentation or comments (e.g. `app.get("fake")`)
  #     to be falsely detected as endpoints.
  #   * Multi-line `"""` strings, raw strings (`#"..."#`, `##"..."##`), and nested
  #     block comments (`/* /* */ */`) to corrupt parser state across lines.
  #
  # This lexer performs a single linear pass that blanks every non-code region
  # (comments and string literal contents) to spaces while keeping newlines and
  # delimiters (`"`, `"""`, `#"`, `"#`, etc., `//`, `/*`, `*/`), and keeping code
  # inside string interpolations `\(` unmasked so braces inside interpolations
  # stay balanced.
  class SwiftLexer
    include MaskedLexer

    MAX_INTERPOLATION_DEPTH = 64

    MAX_MEMO_ENTRIES = 128
    MAX_MEMO_BYTES   = 4 * 1024 * 1024

    @@memo = Hash(UInt64, SwiftLexer).new
    @@memo_bytes = 0_i64
    @@memo_mutex = Mutex.new

    ExtractionResultCache.register_clearer do
      @@memo_mutex.synchronize do
        @@memo.clear
        @@memo_bytes = 0_i64
      end
    end

    def self.for(source : String) : SwiftLexer
      return new(source) if source.bytesize > MAX_MEMO_BYTES
      key = ExtractionResultCache.source_fingerprint(source)
      @@memo_mutex.synchronize do
        if (hit = @@memo[key]?) && hit.source == source
          return hit
        end
      end
      value = new(source)
      @@memo_mutex.synchronize do
        if hit = @@memo[key]?
          return hit if hit.source == source
          @@memo_bytes -= hit.source.bytesize
          @@memo.delete(key)
        end
        while @@memo.size >= MAX_MEMO_ENTRIES || @@memo_bytes + source.bytesize > MAX_MEMO_BYTES
          _, oldest = @@memo.shift
          @@memo_bytes -= oldest.source.bytesize
        end
        @@memo[key] = value
        @@memo_bytes += source.bytesize
      end
      value
    end

    getter chars : Array(Char)
    getter source : String
    @code_chars : Array(Char)?
    @has_comments = false
    @interp_depth : Int32
    @masked_lines : Array(String)?
    @masked_source : String?
    @code_lines : Array(String)?
    @code_source : String?

    def initialize(@source : String)
      @chars = if source.bytesize == source.size
                 Array(Char).new(source.bytesize) { |i| source.byte_at(i).chr }
               else
                 source.chars
               end
      @size = @chars.size
      @masked = @chars.dup
      @spans = [] of Tuple(Symbol, Int32, Int32)
      @interp_depth = 0
      @skip_ranges = nil
      @masked_lines = nil
      @masked_source = nil
      @code_lines = nil
      @code_source = nil
      scan
    end

    private def scan
      i = 0
      while i < @size
        c = @chars[i]
        nxt = i + 1 < @size ? @chars[i + 1] : '\0'

        if c == '/' && nxt == '/'
          i = mask_line_comment(i)
        elsif c == '/' && nxt == '*'
          i = mask_block_comment(i)
        elsif c == '/'
          i = mask_bare_regex(i)
        elsif c == '"' || c == '#'
          i = dispatch_string(i)
        else
          i += 1
        end
      end
    end

    # Length of consecutive '#' characters starting at `start`.
    private def hash_run(start : Int32) : Int32
      h = 0
      while start + h < @size && @chars[start + h] == '#'
        h += 1
      end
      h
    end

    # Verifies whether `count` consecutive '#' characters appear starting at `start`,
    # and ensures they are not immediately followed by an additional '#'.
    private def check_hashes(start : Int32, count : Int32) : Bool
      return true if count == 0
      return false if start + count > @size
      (0...count).each do |k|
        return false if @chars[start + k] != '#'
      end
      if start + count < @size && @chars[start + count] == '#'
        return false
      end
      true
    end

    private def mask_line_comment(start : Int32) : Int32
      @masked[start] = '/'
      @masked[start + 1] = '/' if start + 1 < @size
      i = start + 2
      while i < @size && !@chars[i].in?('\n', '\r')
        @masked[i] = ' '
        i += 1
      end
      @has_comments = true
      @spans << {:comment, start, i}
      i
    end

    # Swift block comments NEST: `/* /* */ */`. Track depth.
    private def mask_block_comment(start : Int32) : Int32
      @masked[start] = '/'
      @masked[start + 1] = '*' if start + 1 < @size
      depth = 1
      i = start + 2
      while i < @size && depth > 0
        c = @chars[i]
        nxt = i + 1 < @size ? @chars[i + 1] : '\0'

        if c == '/' && nxt == '*'
          depth += 1
          @masked[i] = ' '
          @masked[i + 1] = ' '
          i += 2
        elsif c == '*' && nxt == '/'
          depth -= 1
          if depth == 0
            @masked[i] = '*'
            @masked[i + 1] = '/'
            i += 2
            break
          else
            @masked[i] = ' '
            @masked[i + 1] = ' '
            i += 2
          end
        else
          @masked[i] = c.in?('\n', '\r') ? c : ' '
          i += 1
        end
      end
      @has_comments = true
      @spans << {:comment, start, i}
      i
    end

    private def dispatch_string(start : Int32) : Int32
      c = @chars[start]
      hashes = c == '#' ? hash_run(start) : 0
      quote_pos = start + hashes

      return mask_regex(start, hashes) if hashes > 0 && @chars[quote_pos]? == '/'

      # If '#' is not followed by '"', it is an identifier/directive (e.g. #if, #selector)
      if quote_pos >= @size || @chars[quote_pos] != '"'
        return start + (hashes > 0 ? hashes : 1)
      end

      # Check for multi-line """
      is_multiline = quote_pos + 2 < @size && @chars[quote_pos + 1] == '"' && @chars[quote_pos + 2] == '"'
      if is_multiline
        mask_multiline_string(start, hashes)
      else
        mask_single_string(start, hashes)
      end
    end

    # A bare slash can also mean division. Only consider expression
    # starts, and leave the line untouched without a complete literal.
    private def mask_bare_regex(start : Int32) : Int32
      first = @chars[start + 1]? || return start + 1
      return start + 1 if first.whitespace?
      previous = start - 1
      span = @spans.size - 1
      loop do
        while previous >= 0 && @chars[previous].whitespace?
          previous -= 1
        end
        break if span < 0
        kind, from, finish = @spans[span]
        break unless kind == :comment && finish == previous + 1
        previous = from - 1
        span -= 1
      end
      if previous >= 0 && !@chars[previous].in?('=', '(', '[', ':', ',', '{')
        first_word = previous
        while first_word >= 0 && (@chars[first_word].alphanumeric? || @chars[first_word].in?('_', '$'))
          first_word -= 1
        end
        return start + 1 unless previous - first_word == 6 && char_slice(@chars, first_word + 1, previous + 1) == "return" &&
                                (first_word < 0 || @chars[first_word] != '.')
      end
      i = start + 1
      while i < @size && !@chars[i].in?('\n', '\r')
        if @chars[i] == '/'
          return start + 1 if @chars[i - 1].whitespace?
          (start + 1...i).each { |pos| @masked[pos] = ' ' }
          @spans << {:regex, start, i + 1}
          return i + 1
        end
        if @chars[i] == '\\'
          i += 1
          break if i >= @size || @chars[i].in?('\n', '\r')
        end
        i += 1
      end
      start + 1
    end

    # Extended regexes have explicit #/.../# delimiters, so recognizing
    # them never mistakes division for a literal. Interpolation is code.
    private def mask_regex(start : Int32, hashes : Int32) : Int32
      i = start + hashes + 1
      span_start = start
      while i < @size
        char = @chars[i]
        if char == '/' && check_hashes(i + 1, hashes)
          finish = i + hashes + 1
          @spans << {:regex, span_start, finish}
          return finish
        elsif char == '\\' && check_hashes(i + 1, hashes) && @chars[i + hashes + 1]? == '(' && @interp_depth < MAX_INTERPOLATION_DEPTH
          @spans << {:regex, span_start, i + hashes + 2}
          @interp_depth += 1
          i = scan_interpolation(i + hashes + 2, hashes)
          @interp_depth -= 1
          span_start = i
          next
        elsif char == '\\'
          @masked[i] = ' '
          i += 1
          if i < @size
            @masked[i] = ' ' unless @chars[i].in?('\n', '\r')
            i += 1
          end
          next
        end
        @masked[i] = ' ' unless char.in?('\n', '\r')
        i += 1
      end
      @spans << {:regex, span_start, i}
      i
    end

    private def mask_single_string(start : Int32, hashes : Int32) : Int32
      # Delimiters kept
      hashes.times { |k| @masked[start + k] = '#' }
      @masked[start + hashes] = '"'

      i = start + hashes + 1
      span_start = start

      while i < @size
        c = @chars[i]

        # Single-line strings terminate at newline in Swift
        if c.in?('\n', '\r')
          @spans << {:string, span_start, i}
          return i
        end

        # Closing delimiter: " followed by `hashes` '#'
        if c == '"' && check_hashes(i + 1, hashes)
          @masked[i] = '"'
          hashes.times { |k| @masked[i + 1 + k] = '#' }
          finish = i + 1 + hashes
          @spans << {:string, span_start, finish}
          return finish
        end

        # Interpolation: \ followed by `hashes` '#' and '('
        if c == '\\' && check_hashes(i + 1, hashes) && (i + 1 + hashes < @size && @chars[i + 1 + hashes] == '(')
          if @interp_depth >= MAX_INTERPOLATION_DEPTH
            @masked[i] = ' '
            i += 1
            next
          end

          @masked[i] = '\\'
          hashes.times { |k| @masked[i + 1 + k] = '#' }
          @masked[i + 1 + hashes] = '('
          @spans << {:string, span_start, i + 2 + hashes}

          # Parse interpolation (code inside is unmasked)
          @interp_depth += 1
          i = scan_interpolation(i + 2 + hashes, hashes)
          @interp_depth -= 1
          span_start = i
          next
        end

        # Escape sequences
        if c == '\\'
          if hashes == 0
            @masked[i] = ' '
            if i + 1 < @size
              @masked[i + 1] = (@chars[i + 1] == '\n' ? '\n' : ' ')
              i += 2
            else
              i += 1
            end
            next
          else
            # In raw strings, only \ followed by `hashes` '#' escapes
            if check_hashes(i + 1, hashes)
              @masked[i] = ' '
              hashes.times { |k| @masked[i + 1 + k] = ' ' }
              esc_target = i + 1 + hashes
              if esc_target < @size
                @masked[esc_target] = (@chars[esc_target] == '\n' ? '\n' : ' ')
                i = esc_target + 1
              else
                i = esc_target
              end
              next
            else
              @masked[i] = ' '
              i += 1
              next
            end
          end
        end

        @masked[i] = ' '
        i += 1
      end

      @spans << {:string, span_start, i}
      i
    end

    private def mask_multiline_string(start : Int32, hashes : Int32) : Int32
      hashes.times { |k| @masked[start + k] = '#' }
      3.times { |k| @masked[start + hashes + k] = '"' }

      i = start + hashes + 3
      span_start = start

      while i < @size
        c = @chars[i]

        # Closing delimiter: """ followed by `hashes` '#'
        if c == '"' && i + 2 < @size && @chars[i + 1] == '"' && @chars[i + 2] == '"' && check_hashes(i + 3, hashes)
          3.times { |k| @masked[i + k] = '"' }
          hashes.times { |k| @masked[i + 3 + k] = '#' }
          finish = i + 3 + hashes
          @spans << {:string, span_start, finish}
          return finish
        end

        # Interpolation: \ followed by `hashes` '#' and '('
        if c == '\\' && check_hashes(i + 1, hashes) && (i + 1 + hashes < @size && @chars[i + 1 + hashes] == '(')
          if @interp_depth >= MAX_INTERPOLATION_DEPTH
            @masked[i] = ' '
            i += 1
            next
          end

          @masked[i] = '\\'
          hashes.times { |k| @masked[i + 1 + k] = '#' }
          @masked[i + 1 + hashes] = '('
          @spans << {:string, span_start, i + 2 + hashes}

          @interp_depth += 1
          i = scan_interpolation(i + 2 + hashes, hashes)
          @interp_depth -= 1
          span_start = i
          next
        end

        # Escape sequences
        if c == '\\'
          if hashes == 0
            @masked[i] = ' '
            if i + 1 < @size
              @masked[i + 1] = (@chars[i + 1] == '\n' ? '\n' : ' ')
              i += 2
            else
              i += 1
            end
            next
          else
            if check_hashes(i + 1, hashes)
              @masked[i] = ' '
              hashes.times { |k| @masked[i + 1 + k] = ' ' }
              esc_target = i + 1 + hashes
              if esc_target < @size
                @masked[esc_target] = (@chars[esc_target] == '\n' ? '\n' : ' ')
                i = esc_target + 1
              else
                i = esc_target
              end
              next
            else
              @masked[i] = ' '
              i += 1
              next
            end
          end
        end

        @masked[i] = c.in?('\n', '\r') ? c : ' '
        i += 1
      end

      @spans << {:string, span_start, i}
      i
    end

    # Parses code inside an interpolation hole `\( ... )` (or `\#( ... )`).
    # Code inside is kept UNMASKED in `@masked`, including braces, closures, and method calls.
    # Delimiter ')' closing the hole is kept.
    private def scan_interpolation(start : Int32, outer_hashes : Int32) : Int32
      depth = 1
      i = start

      while i < @size && depth > 0
        c = @chars[i]
        nxt = i + 1 < @size ? @chars[i + 1] : '\0'

        if c == '/' && nxt == '/'
          i = mask_line_comment(i)
        elsif c == '/' && nxt == '*'
          i = mask_block_comment(i)
        elsif c == '/'
          i = mask_bare_regex(i)
        elsif c == '"' || c == '#'
          i = dispatch_string(i)
        elsif c == '('
          depth += 1
          @masked[i] = '('
          i += 1
        elsif c == ')'
          depth -= 1
          if depth == 0
            @masked[i] = ')'
            i += 1
            break
          else
            @masked[i] = ')'
            i += 1
          end
        else
          @masked[i] = c
          i += 1
        end
      end

      i
    end

    # Masking only substitutes ASCII for original characters. An ASCII
    # source therefore has exactly one byte for every output character.
    private def render(chars : Array(Char)) : String
      if @source.bytesize == @size
        String.new(@size) do |buffer|
          @size.times { |i| buffer[i] = chars[i].ord.to_u8 }
          {@size, @size}
        end
      else
        String.build(@source.bytesize) { |io| chars.each { |char| io << char } }
      end
    end

    def masked_source : String
      @masked_source ||= if @spans.empty?
                           @source
                         else
                           render(@masked)
                         end
    end

    @syntax_source : String?

    # Preserve the public mask's comment markers for lexer clients, but
    # present them as whitespace when matching Swift tokens.
    def syntax_source : String
      @syntax_source ||= if @has_comments
                           masked_source.gsub(/\/\/|\/\*|\*\//, "  ")
                         else
                           masked_source
                         end
    end

    # Regex offsets are bytes, while the parser indexes characters. Move
    # forward once per scan instead of decoding every prefix twice.
    def scan_syntax(pattern : Regex, &) : Nil
      text = syntax_source
      ascii = text.bytesize == @size
      byte = offset = 0
      text.scan(pattern) do |match|
        if ascii
          yield match, match.byte_begin, match.byte_end
        else
          while byte < match.byte_begin
            byte += @masked[offset].bytesize
            offset += 1
          end
          start = offset
          while byte < match.byte_end
            byte += @masked[offset].bytesize
            offset += 1
          end
          yield match, start, offset
        end
      end
    end

    # Code and mask can differ in byte length but share character offsets.
    def code_slice(start : Int32, finish : Int32) : String
      return code_source.byte_slice(start, finish - start) if code_source.bytesize == @size
      char_slice(code_chars, start, finish)
    end

    def masked_slice(start : Int32, finish : Int32) : String
      mask = masked_source
      return mask.byte_slice(start, finish - start) if mask.bytesize == @masked.size
      char_slice(@masked, start, finish)
    end

    private def char_slice(chars : Array(Char), start : Int32, finish : Int32) : String
      String.build(finish - start) do |io|
        (start...finish).each { |i| io << chars[i] }
      end
    end

    def masked_lines : Array(String)
      @masked_lines ||= masked_source.lines
    end

    # The parser can share the aligned character buffer directly. In the
    # common comment-free case neither another array nor a string is needed.
    def code_chars : Array(Char)
      @code_chars ||= begin
        if !@has_comments
          @chars
        else
          chars = @chars.dup
          @spans.each do |(kind, start, finish)|
            next unless kind == :comment
            (start...finish).each do |idx|
              chars[idx] = ' ' unless chars[idx].in?('\n', '\r')
            end
          end
          chars
        end
      end
    end

    # Source with comments blanked to spaces, but string literals intact.
    def code_source : String
      @code_source ||= if code_chars.same?(@chars)
                         @source
                       else
                         render(code_chars)
                       end
    end

    def code_lines : Array(String)
      @code_lines ||= code_source.lines
    end
  end
end
