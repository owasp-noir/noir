require "./masked_lexer"

module Noir
  # PhpLexer is a hand-rolled structural lexer for PHP source. It exists to
  # replace the per-analyzer character state machines that every PHP analyzer
  # re-implements (balanced-brace matching, statement-end scanning, string/
  # comment skip ranges) with a single shared pass that is:
  #
  #   * open/close-tag aware — a `.php` file is HTML with islands of code in
  #     it, so everything outside `<?php … ?>` is inert output text. Lexing it
  #     as code let a lone apostrophe in `<h1>Today's report</h1>` open a
  #     string that masked the rest of the file, silently dropping every route
  #     declared below it.
  #   * heredoc/nowdoc aware — `<<<EOT … EOT` / `<<<'EOT' … EOT` bodies are
  #     masked, so route-shaped text or stray `{};` inside a heredoc can no
  #     longer leak as a false endpoint or corrupt a brace/statement bound.
  #     None of the pre-existing scanners handled `<<<` at all.
  #   * PHP-8 attribute aware — `#[Route(...)]` is code, not a `#` comment.
  #   * linear on multi-byte input — the source is materialised once into an
  #     `Array(Char)` with O(1) indexing, so CJK-commented controllers stay
  #     O(n) instead of the O(n^2) that `String#[](Int)` caused.
  #
  # The lexer masks every non-code region (inline HTML, strings, comments,
  # heredoc/nowdoc bodies) into spaces in `@masked` while preserving newlines and overall
  # length, so the structural helpers in `Noir::MaskedLexer` are plain depth
  # counters over `@masked` with no string-state bookkeeping of their own.
  class PhpLexer
    # Supplies `@masked`/`@size`/`@spans`/`@skip_ranges` plus the shared
    # `matching_delimiter`, `statement_end`, `skip_ranges`, `in_code?` and
    # identifier predicates.
    include MaskedLexer

    # ASCII strings support constant-time character indexing without a
    # second array. Keep original characters only for multibyte sources.
    @original : String | Array(Char)
    getter? ascii : Bool

    # `source` is a whole `.php` file by default, so lexing starts in HTML
    # mode: nothing is code until the first `<?php` / `<?=`. Pass
    # `php_mode: true` when `source` is a fragment already carved out of a PHP
    # region (a closure body handed back for a recursive pass, say), which by
    # construction has no opening tag of its own.
    def initialize(source : String, *, php_mode : Bool = false)
      @source = source
      # For ASCII the character count is known and every byte is a code
      # point. Fill the buffer directly instead of appending one by one.
      @ascii = source.ascii_only?
      @masked = if @ascii
                  bytes = source.to_slice
                  Array(Char).new(bytes.size) { |i| bytes[i].unsafe_chr }
                else
                  source.chars
                end
      @size = @masked.size
      @original = source.bytesize == @size ? source : @masked.dup
      @spans = [] of Tuple(Symbol, Int32, Int32)
      @skip_ranges = nil
      scan(php_mode)
    end

    # Scan forward in place. Lookahead always sees unmodified characters.
    # Only non-code regions need writes, and their newlines stay intact.
    # Each masked region is recorded in `@spans`.
    private def scan(php_mode : Bool)
      i = php_mode ? 0 : mask_inline_html(0)
      while i < @size
        c = @masked[i]

        # `?>` leaves PHP mode. This test sits alongside the string/comment/
        # heredoc branches rather than ahead of them on purpose: those branches
        # consume their whole region, so a `?>` written inside a literal or a
        # block comment never reaches the top of this loop and cannot close
        # the block.
        if c == '?' && @masked[i + 1]? == '>'
          i = mask_inline_html(i)
        elsif c == '/' && @masked[i + 1]? == '/'
          i = mask_line_comment(i)
        elsif c == '#' && @masked[i + 1]? != '['
          # `#` is a line comment, but `#[` opens a PHP 8 attribute (code).
          i = mask_line_comment(i)
        elsif c == '/' && @masked[i + 1]? == '*'
          i = mask_block_comment(i)
        elsif c == '<' && @masked[i + 1]? == '<' && i + 2 < @size && @masked[i + 2] == '<'
          i = (doc = heredoc_at(i)) ? mask_literal(i, doc) : i + 1
        elsif c == '\'' || c == '"' || c == '`'
          i = mask_literal(i, c)
        else
          i += 1
        end
      end
      @contexts = nil
    end

    # `start` is the first character of an inert region: the top of a file that
    # has not opened PHP yet, or the `?` of the `?>` that just closed it.
    # Everything from there up to and including the next open tag is literal
    # output, not code — masking it is what stops an apostrophe in prose, a
    # `#`, a `//` or a `<<<` in markup from opening a string, a comment or a
    # heredoc that runs to EOF and swallows the code below.
    #
    # The region is blanked into `@masked` with its line breaks kept (every
    # analyzer reports `code_path` lines from these offsets, so the character
    # count and the newline positions have to survive) and recorded as a single
    # `:html` span. Returns the index just past the open tag, or `@size` when
    # the file never opens PHP again — a file whose last PHP block runs to EOF
    # without a closing `?>` is the recommended style, not an error.
    private def mask_inline_html(start : Int32) : Int32
      i = start
      while i < @size
        if len = open_tag_len(i)
          @masked.fill(' ', i, len)
          i += len
          @spans << {:html, start, i}
          return i
        end
        c = @masked[i]
        @masked[i] = ' ' unless c.in?('\n', '\r')
        i += 1
      end
      @spans << {:html, start, @size} if start < @size
      @size
    end

    # Length of the PHP open tag at `i`, or nil when `i` isn't one. `<?=` is
    # the short echo tag and opens code just like `<?php`, which is spelled
    # case-insensitively and must be followed by whitespace or EOF (`<?phpinfo`
    # is text). The bare `<?` short tag is accepted too — legacy files that use
    # it would otherwise be read as one giant HTML blob and lose every route —
    # except before `xml`, which would make an XML processing instruction open
    # a PHP block in a template.
    private def open_tag_len(i : Int32) : Int32?
      return unless @masked[i] == '<' && i + 1 < @size && @masked[i + 1] == '?'
      return 3 if @masked[i + 2]? == '='
      if @masked[i + 2]?.try(&.downcase) == 'p' &&
         @masked[i + 3]?.try(&.downcase) == 'h' &&
         @masked[i + 4]?.try(&.downcase) == 'p'
        after = @masked[i + 5]?
        return 5 if after.nil? || after.ascii_whitespace?
        return
      end
      return if @masked[i + 2]?.try(&.downcase) == 'x' &&
                @masked[i + 3]?.try(&.downcase) == 'm' &&
                @masked[i + 4]?.try(&.downcase) == 'l'
      2
    end

    # Blank from `start` (a `/` or `#`) to end of line; the newline itself is
    # left intact. Returns the index just past the comment body.
    private def mask_line_comment(start : Int32) : Int32
      stop = line_comment_end(start)
      @spans << {:comment, start, stop}
      stop
    end

    private def line_comment_end(start : Int32) : Int32
      i = start
      while i < @size && !@masked[i].in?('\n', '\r')
        # A `//` or `#` comment also ends at `?>`: PHP leaves the tag outside
        # the comment so that it still closes the block. Without this a
        # one-line `<?php // note ?>` would keep the lexer in PHP mode over all
        # the markup that follows.
        break if @masked[i] == '?' && @masked[i + 1]? == '>'
        @masked[i] = ' '
        i += 1
      end
      i
    end

    private def mask_block_comment(start : Int32) : Int32
      stop = block_comment_end(start)
      @spans << {:comment, start, stop}
      stop
    end

    private def block_comment_end(start : Int32) : Int32
      # Blank the `/*` opener first and scan for `*/` from after it, so a
      # `/*/` is NOT mis-read as a self-closing comment (the opener's own `*`
      # must not double as the closer's `*`).
      @masked[start] = @masked[start + 1] = ' '
      i = start + 2
      while i < @size
        if @masked[i] == '*' && i + 1 < @size && @masked[i + 1] == '/'
          @masked[i] = @masked[i + 1] = ' '
          i += 2
          break
        end
        @masked[i] = ' ' unless @masked[i].in?('\n', '\r')
        i += 1
      end
      i
    end

    private record Heredoc, label : Int32, length : Int32, body : Int32, nowdoc : Bool
    private alias Context = Char | Heredoc

    # Only interpolated literals need a stack. Reuse its storage across
    # tokens but don't retain it once scanning is finished.
    private getter contexts : Array(Context) { [] of Context }

    # A quote or heredoc can contain an expression which in turn contains
    # another literal. Keep just one span for the outer token, even when
    # nested literals share its delimiter. '}' denotes an expression.
    private def mask_literal(start : Int32, token : Context) : Int32
      state = token
      i = if token.is_a?(Heredoc)
            token.body
          else
            @masked[start] = ' '
            start + 1
          end
      loop do
        if state == '}'
          break if i >= @size
          c = @masked[i]
          if c == '}'
            @masked[i] = ' '
            i += 1
            state = contexts.pop
          elsif c == '/' && @masked[i + 1]? == '/' || c == '#' && @masked[i + 1]? != '['
            i = line_comment_end(i)
          elsif c == '/' && @masked[i + 1]? == '*'
            i = block_comment_end(i)
          elsif c == '<' && @masked[i + 1]? == '<' && @masked[i + 2]? == '<' && (doc = heredoc_at(i))
            contexts << state
            state = doc
            i = doc.body
          elsif c.in?('{', '"', '\'', '`')
            contexts << state
            state = c == '{' ? '}' : c
            @masked[i] = ' '
            i += 1
          else
            @masked[i] = ' ' unless c.in?('\n', '\r')
            i += 1
          end
          next
        end

        if state.is_a?(Heredoc)
          i, interpolate = mask_doc_text(i, state)
        else
          i, interpolate = mask_quoted_text(i, state)
        end
        if interpolate
          contexts << state
          state = '}'
          @masked[i] = @masked[i + 1] = ' '
          i += 2
        else
          state = @contexts.try(&.pop?) || break
        end
      end
      kind = token.is_a?(Heredoc) ? :heredoc : (token == '`' ? :command : :string)
      @spans << {kind, start, i}
      i
    end

    private def interpolation_at?(c : Char, i : Int32) : Bool
      (c == '{' && @masked[i + 1]? == '$') || (c == '$' && @masked[i + 1]? == '{')
    end

    # Stop before braced interpolation or just past the closing quote.
    private def mask_quoted_text(i : Int32, quote : Char) : Tuple(Int32, Bool)
      chars = @masked
      while i < chars.size
        c = chars[i]
        if c == quote
          chars[i] = ' '
          return {i + 1, false}
        elsif c == '\\'
          chars[i] = ' '
          i += 1
          break if i == chars.size
        elsif quote != '\'' && interpolation_at?(c, i)
          return {i, true}
        end
        chars[i] = ' ' unless chars[i].in?('\n', '\r')
        i += 1
      end
      {i, false}
    end

    # Validate the entire opener before modifying any characters.
    private def heredoc_at(start : Int32) : Heredoc?
      i = start + 3
      # optional spaces/tabs between <<< and the label
      while i < @size && (@masked[i] == ' ' || @masked[i] == '\t')
        i += 1
      end

      quote = '\0'
      if i < @size && (@masked[i] == '"' || @masked[i] == '\'')
        quote = @masked[i]
        i += 1
      end

      label_start = i
      # PHP labels start with a letter, `_` or a >=0x80 byte — never a digit;
      # a digit-leading run means this `<<<` isn't a heredoc opener.
      return unless i < @size && ident_start?(@masked[i])
      while i < @size && ident_char?(@masked[i])
        i += 1
      end
      label_size = i - label_start
      return if quote != '\0' && (i >= @size || @masked[i] != quote)
      i += 1 if quote != '\0'

      # Blanks may precede a label but cannot follow it.
      return unless i < @size && @masked[i].in?('\r', '\n')
      @masked.fill(' ', start, i - start)
      Heredoc.new(label_start, label_size, i, quote == '\'')
    end

    # A closing label counts only at a line boundary in the current
    # literal, never inside a nested expression, comment or string.
    private def mask_doc_text(i : Int32, doc : Heredoc) : Tuple(Int32, Bool)
      chars = @masked
      while i < chars.size
        c = chars[i]
        case c
        when '\r', '\n'
          i += 1
          i += 1 if c == '\r' && chars[i]? == '\n'
          while i < chars.size && chars[i].in?(' ', '\t')
            chars[i] = ' '
            i += 1
          end
          if matches_label?(i, doc.label, doc.length)
            @masked.fill(' ', i, doc.length)
            return {i + doc.length, false}
          end
          next
        when '\\'
          if !doc.nowdoc && i + 1 < chars.size && !chars[i + 1].in?('\r', '\n')
            chars[i] = ' '
            i += 1
          end
        when '{', '$'
          return {i, true} if !doc.nowdoc && interpolation_at?(c, i)
        end
        chars[i] = ' '
        i += 1
      end
      {i, false}
    end

    # The opener is already masked. Compare against the original label
    # without copying it into an array and joining it for each heredoc.
    private def matches_label?(pos : Int32, start : Int32, length : Int32) : Bool
      return false if length > @size - pos
      length.times do |idx|
        return false if @masked[pos + idx] != @original[start + idx]
      end
      pos + length == @size || !ident_char?(@masked[pos + length])
    end

    # ---- structural helpers (character indices) ----------------------------
    #
    # `matching_delimiter`, `statement_end`, `skip_ranges` and `in_code?` come
    # from `Noir::MaskedLexer`. Only the PHP-specific ones live here.

    # PHP spans never nest (unlike C#/Scala interpolation), so they are
    # sorted and disjoint: find the first span ending after `pos` instead
    # of the shared linear scan, which made a per-match
    # `in_code?` walk quadratic on string-heavy files.
    def span_at(pos : Int32) : Tuple(Symbol, Int32, Int32)?
      index = @spans.bsearch_index { |(_, _, stop)| stop > pos } || return
      span = @spans[index]
      span if span[1] <= pos
    end

    def in_code?(pos : Int32) : Bool
      0 <= pos < @size && span_at(pos).nil?
    end

    # A masked value still occupies its position in an expression.
    def literal?(pos : Int32) : Bool
      span = span_at(pos) || return false
      span[0].in?(:string, :heredoc, :command)
    end

    # Only consumers asking for locations pay for this index. A parser
    # may visit many classes in one file, in any order.
    private getter line_breaks : Array(Int32) do
      breaks = [] of Int32
      @masked.each_with_index do |c, pos|
        breaks << pos if c == '\n' || (c == '\r' && @masked[pos + 1]? != '\n')
      end
      breaks
    end

    def line_at(pos : Int32) : Int32
      breaks = line_breaks
      (breaks.bsearch_index { |i| i >= pos } || breaks.size) + 1
    end

    # Like without_comments, for a single declaration's leading text.
    # Search disjoint spans so slicing one prelude never copies the file.
    def prelude(from : Int32, to : Int32) : String
      return "" if from >= to
      first = @spans.bsearch_index { |(_, _, stop)| stop > from }
      return source(from...to) unless first && @spans[first][1] < to
      render_slice(from, to, first, keep_docblocks: true)
    end

    # The source with its comments blanked to spaces and everything else —
    # string literals, heredocs, inline HTML — left as written. Same length and
    # line breaks as the source, so offsets and line numbers computed on it
    # hold for the original. This is what lets a regex-driven adapter skip
    # `// $app->get('/old')` without losing the route text inside strings.
    #
    # Docblocks (`/** … */`) are kept unless `keep_docblocks` is false:
    # Doctrine-style `@Route` annotations live in them, and PHP only reads
    # annotations from that form.
    def without_comments(keep_docblocks : Bool = true) : String
      render_slice(0, @size, 0, keep_docblocks)
    end

    # A prelude often contains only attributes, strings and docblocks.
    # Allocate the builder only when a comment actually needs blanking.
    private def render_slice(from : Int32, to : Int32, first : Int32, keep_docblocks : Bool) : String
      original = @original
      whole_file = from == 0 && to == @size
      io = nil
      pos = from
      (first...@spans.size).each do |idx|
        kind, start, stop = @spans[idx]
        break if start >= to
        next unless kind == :comment
        next if keep_docblocks && docblock?(start)
        io ||= String::Builder.new(whole_file ? @source.bytesize : to - from)
        start = Math.max(start, from)
        stop = Math.min(stop, to)
        write_original(io, original, pos, start)
        # The mask already contains just spaces and line endings here.
        (start...stop).each { |i| io.write_byte(@masked[i].ord.to_u8) }
        pos = stop
      end
      return whole_file ? @source : source(from...to) unless io
      write_original(io, original, pos, to)
      io.to_s
    end

    private def write_original(io : IO, original : String | Array(Char), start : Int32, stop : Int32) : Nil
      if original.is_a?(String)
        io.write(original.to_slice[start...stop])
      else
        # Even in a multibyte file most PHP syntax is a single byte.
        (start...stop).each do |i|
          c = original[i]
          if c.ascii?
            io.write_byte(c.ord.to_u8)
          else
            io << c
          end
        end
      end
    end

    def source_char(pos : Int32) : Char
      @original[pos]
    end

    # Access the original text in O(range), even after masking. Repeated
    # String slices at character offsets would be quadratic on UTF-8 input.
    def source(range : Range(Int32, Int32)) : String
      original = @original
      return original[range] if original.is_a?(String)
      String.build(range.size) { |io| range.each { |i| io << original[i] } }
    end

    # `/**` followed by whitespace — PHP's T_DOC_COMMENT. `/**/` is a plain
    # empty comment.
    private def docblock?(start : Int32) : Bool
      @original[start + 1]? == '*' && @original[start + 2]? == '*' &&
        @original[start + 3]?.in?(' ', '\t', '\n', '\r')
    end

    # Index of the first top-level expression terminator (`,` `;` or a closing
    # `) ] }` that would pop above the starting level) at or after `start_pos`.
    # Mirrors `find_arrow_expression_end`.
    def expression_end(start_pos : Int32) : Int32
      paren = 0
      bracket = 0
      brace = 0
      i = start_pos < 0 ? 0 : start_pos
      while i < @size
        case @masked[i]
        when '('
          paren += 1
        when ')'
          return i if paren == 0 && bracket == 0 && brace == 0
          paren -= 1 if paren > 0
        when '['
          bracket += 1
        when ']'
          return i if paren == 0 && bracket == 0 && brace == 0
          bracket -= 1 if bracket > 0
        when '{'
          brace += 1
        when '}'
          return i if paren == 0 && bracket == 0 && brace == 0
          brace -= 1 if brace > 0
        when ',', ';'
          return i if paren == 0 && bracket == 0 && brace == 0
        end
        i += 1
      end
      @size
    end
  end
end
