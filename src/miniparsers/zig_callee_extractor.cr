require "../models/file_role"
require "../models/endpoint"
require "./callee_extractor_base"

# Shared structural helper for the Zig framework analyzers (jetzig, zap,
# httpz, tokamak). Zig has no vendored tree-sitter grammar in noir, so the
# analyzers lean on this hand-rolled miniparser for two jobs:
#
#   * `function_table` / `function_bodies` — index every `fn name(...) { … }`
#     in a source file so a route whose handler lives in a named function
#     (httpz `router.get("/x", getUser, .{})`, tokamak `.get("/", hello)`)
#     can resolve that handler's body for callee extraction.
#   * `callees_for_body` — pull the 1-hop function calls out of a handler
#     body, used by `--include-callee` and `--ai-context`.
#
# The scanners blank out comments and string/char literals first
# (`strip_non_code`) so a call-shaped token inside a doc-string or a `//`
# comment is never surfaced as a phantom callee, and they address the
# source through an `Array(Char)` (O(1) indexing) so a single non-ASCII byte
# anywhere in the file can't turn the per-character loops into O(n²).
module Noir::ZigCalleeExtractor
  extend self
  include Noir::CalleeExtractorBase

  alias FunctionBody = NamedTuple(body: String, path: String, start_line: Int32)
  alias FunctionInfo = NamedTuple(name: String, body: String, declaration: Int32, declaration_line: Int32, start_line: Int32, open: Int32, close: Int32)

  # Zig keywords that are followed by `(` in normal code (`if (…)`,
  # `while (…)`, `switch (…)`, `catch (…)`) and would otherwise be reported
  # as callees. `fn`/`return`/`try` etc. never precede a call paren directly
  # but are kept here for clarity.
  KEYWORDS = Set{
    "addrspace", "align", "allowzero", "and", "anyframe", "anytype", "asm",
    "async", "await", "break", "callconv", "catch", "comptime", "const",
    "continue", "defer", "else", "enum", "errdefer", "error", "export",
    "extern", "fn", "for", "if", "inline", "noalias", "noinline", "nosuspend",
    "opaque", "or", "orelse", "packed", "pub", "resume", "return",
    "linksection", "struct", "suspend", "switch", "test", "threadlocal",
    "try", "union", "unreachable", "usingnamespace", "var", "volatile",
    "while",
  }

  # A `.zig` file that belongs to a *vendored copy of a framework* checked into
  # the source tree (`zig-pkg/zap/…`, `src/deps/tokamak/…`) rather than to the
  # application. Such trees ship the framework's own tests and examples
  # (`zap/src/tests/test_auth.zig`'s `.path = "/test"`, `tokamak/example/`'s
  # `@"GET /:name"`), whose route literals would otherwise surface as phantom
  # app endpoints. The standard fetched-dependency cache (`.zig-cache`) is
  # already pruned upstream; this matches the manual-vendoring layouts —
  # a vendor directory immediately followed by a framework package directory.
  VENDORED_FRAMEWORK = Noir::FileRole::Convention.new(:vendored, path: %r{/(?:deps|dep|lib|libs|vendor|vendored|pkg|pkgs|zig-pkg|packages|third_party|third-party|modules|subprojects|external|\.deps)/(?:zap|httpz|http\.zig|tokamak|jetzig|zmpl|zmd)/})

  # Takes the scan-base-relative path (`Analyzer#base_relative_path`),
  # never the absolute one — the vendoring layout is a property of the
  # project, not of the directory the checkout happens to sit in.
  def vendored_framework_path?(relative_path : String) : Bool
    Noir::FileRole.classify(relative_path.gsub('\\', '/'), VENDORED_FRAMEWORK).vendored?
  end

  # Zig tests may have a descriptive string, a declaration identifier
  # (including a quoted keyword), or no name. Strings are blank in code.
  TEST_BLOCK_RE = /(?<![A-Za-z0-9_.@])test(?:\s+(?:[A-Za-z_]\w*|@(?:"[\w-]+")?))?\s*\{/

  # Character ranges of test blocks, brace-matched on the string-blanked source so a
  # `{`/`}` inside a literal can't throw the matching off. `in_test_block?`
  # then lets an analyzer drop a route whose registration sits inside one.
  record TestBlockRange, start : Int32, stop : Int32, max_stop : Int32

  def test_block_ranges(stripped : String, pairs : Hash(Int32, Int32)? = nil) : Array(TestBlockRange)
    ranges = [] of TestBlockRange
    return ranges unless stripped.includes?("test")

    # ZigSourceIndex has already matched these braces. Standalone callers
    # need only a brace stack and can ignore delimiters inside literals.
    unless pairs
      pairs = {} of Int32 => Int32
      stack = [] of Int32
      stripped = strip_non_code(stripped)
      stripped.each_char_with_index do |char, index|
        if char == '{'
          stack << index
        elsif char == '}'
          if open = stack.pop?
            pairs[open] = index
          end
        end
      end
    end

    max_stop = 0
    stripped.scan(TEST_BLOCK_RE) do |m|
      close = pairs[m.end(0) - 1]? || next
      max_stop = close if close > max_stop
      ranges << TestBlockRange.new(m.begin(0), close, max_stop)
    end
    ranges
  end

  # The ranges are emitted in source order. A prefix maximum end keeps nested
  # ranges correct while allowing each route event to check membership in
  # O(log n) instead of walking every test block.
  def in_test_block?(offset : Int32, ranges : Array(TestBlockRange)) : Bool
    low = 0
    high = ranges.size
    while low < high
      middle = (low + high) // 2
      if ranges[middle].start < offset
        low = middle + 1
      else
        high = middle
      end
    end

    index = low - 1
    index >= 0 && ranges[index].max_stop > offset
  end

  # Quoted identifiers can name keywords. Keep the full spelling so
  # @"error" and an unquoted keyword follow different filtering rules.
  IDENTIFIER     = /(?:[A-Za-z_]\w*|@"[\w-]+")/
  CALL_REGEX     = /(?<![\w.@])((#{IDENTIFIER})(?:\s*\.\s*#{IDENTIFIER})*)\s*\(/
  FUNCTION_REGEX = /(?<![\w.@])fn\s+(#{IDENTIFIER})\s*\(/

  NESTED_DECLARATION = /#{FUNCTION_REGEX}|#{TEST_BLOCK_RE}/

  # ---- public entry points (String overloads) -----------------------------

  alias Prepared = NamedTuple(comments: String, non_code: String, non_code_chars: Array(Char), line_starts: Array(Int32))

  def prepare(source : String) : Prepared
    # Count line starts while decoding. Masking preserves every newline
    # and all positions are measured in characters.
    chars = Array(Char).new(source.size_known? ? source.size : source.bytesize)
    starts = [0] of Int32
    source.each_char do |ch|
      chars << ch
      starts << chars.size if ch == '\n'
    end
    text, code = prepare_views(source, chars)
    {
      comments:       text,
      non_code:       code,
      non_code_chars: chars,
      line_starts:    starts,
    }
  end

  # Build the literal-preserving view only for a mixture of strings
  # and other masks. Otherwise one of the views can be reused.
  private def prepare_views(source : String, chars : Array(Char)) : Tuple(String, String)
    return {source, source} unless strip_non_code_needed?(source)

    preserved = nil.as(String::Builder?)
    cursor = 0
    has_literal = has_comment = false
    each_mask(chars) do |start, count, literal|
      if literal
        has_literal = true
        if has_comment
          output = preserved ||= String::Builder.new(source.bytesize)
          cursor = copy_until(output, chars, cursor, start + count)
        end
      else
        # When a string came first, recover the prefix just once from
        # source. The character buffer has already lost those strings.
        if has_literal && !has_comment
          output = preserved = String::Builder.new(source.bytesize)
          source.each_char_with_index do |ch, i|
            break if i == start
            output << ch
          end
          cursor = start
        end
        has_comment = true
      end
      chars.fill(' ', start, count)
    end

    code = has_literal || has_comment ? masked_string(chars, source.bytesize) : source
    if output = preserved
      copy_until(output, chars, cursor, chars.size)
      {output.to_s, code}
    else
      {has_comment ? code : source, code}
    end
  end

  private def copy_until(output : String::Builder, chars : Array(Char), cursor : Int32, stop : Int32) : Int32
    while cursor < stop
      output << chars[cursor]
      cursor += 1
    end
    cursor
  end

  private def masked_string(chars : Array(Char), capacity : Int32) : String
    # Masking may have blanked every multibyte character in the input.
    # In that case each remaining character occupies exactly one byte.
    if chars.all?(&.ascii?)
      return String.new(chars.size) do |buffer|
        bytes = Slice.new(buffer, chars.size)
        chars.each_with_index { |ch, i| bytes[i] = ch.ord.to_u8 }
        {chars.size, chars.size}
      end
    end
    String.build(capacity) { |io| chars.each { |ch| io << ch } }
  end

  def strip_non_code(source : String) : String
    # Fast path: nothing to blank when the source has no comment, multiline
    # string, char-literal, or double-quoted string markers. `/`/`\`/`'`/`"`
    # are single-byte ASCII, so byte_index (memchr) is allocation-free.
    return source unless strip_non_code_needed?(source)
    chars = source.chars
    each_mask(chars) { |start, count, _| chars.fill(' ', start, count) }
    masked_string(chars, source.bytesize)
  end

  # Like `strip_non_code` but keeps the contents of double-quoted string
  # literals — route paths live inside `"…"`, so the framework analyzers scan
  # this form to read the URL while still ignoring routes that sit in a
  # comment, a `\\` multiline doc-string, or a char literal.
  def strip_comments(source : String) : String
    # Fast path: with no `//`, `\\`, or `'` there is nothing to blank
    # (double-quoted strings are preserved as-is).
    return source unless strip_comments_needed?(source)
    chars = source.chars
    each_mask(chars) { |start, count, literal| chars.fill(' ', start, count) unless literal }
    masked_string(chars, source.bytesize)
  end

  def function_table(source : String, file_path : String) : Array(FunctionInfo)
    code = strip_non_code(source)
    chars = code.chars
    function_table_from(chars, file_path, line_starts(chars), stripped_str: code)
  end

  # Same as `function_table` but reuses an already-stripped char array from
  # `prepare` / `strip_non_code`, so callers that already paid for a strip
  # don't re-walk the file.
  def function_table_from(stripped : Array(Char), file_path : String) : Array(FunctionInfo)
    function_table_from(stripped, file_path, line_starts(stripped))
  end

  # Same as `function_table_from`, using the line index already prepared by
  # `prepare` so route and function attribution share one source pass.
  def function_table_from(stripped : Array(Char), file_path : String, starts : Array(Int32), pairs : Hash(Int32, Int32)? = nil, stripped_str : String = stripped.join) : Array(FunctionInfo)
    table = [] of FunctionInfo

    # Compare lengths once. String#ascii_only? would walk the entire
    # source again for every definition in a file with ASCII code.
    single_byte = stripped_str.bytesize == stripped.size
    stripped_str.scan(FUNCTION_REGEX) do |match|
      open_paren = match.end(0) - 1
      close_paren = pairs ? pairs[open_paren]? : find_matching(stripped, open_paren, '(', ')')
      next if close_paren.nil?

      brace = function_body_open(stripped, close_paren + 1, pairs)
      next if brace.nil?
      close_brace = pairs ? pairs[brace]? : find_matching(stripped, brace, '{', '}')
      next if close_brace.nil?

      body = single_byte ? stripped_str.byte_slice(brace + 1, close_brace - brace - 1) : stripped[(brace + 1)...close_brace].join
      declaration = match.begin(0)
      table << {
        name:             match[1],
        body:             body,
        declaration:      declaration,
        declaration_line: line_at(starts, declaration),
        start_line:       line_at(starts, brace),
        open:             brace,
        close:            close_brace,
      }
    end

    table
  end

  # Convenience map keyed by simple function name. When two functions share a
  # name (e.g. several zap endpoint structs each defining `get`) the first
  # wins; callers that need struct scoping should filter `function_table`
  # by offset instead.
  def function_bodies(source : String, file_path : String) : Hash(String, FunctionBody)
    function_bodies_from(function_table(source, file_path), file_path)
  end

  def function_bodies_from(table : Array(FunctionInfo), file_path : String) : Hash(String, FunctionBody)
    bodies = {} of String => FunctionBody
    table.each do |info|
      next if bodies.has_key?(info[:name])
      bodies[info[:name]] = {body: info[:body], path: file_path, start_line: info[:start_line]}
    end
    bodies
  end

  def callees_for_body(body : String, file_path : String, start_line : Int32) : Array(Entry)
    entries = [] of Entry
    seen = Set(String).new

    body = strip_non_code(body)
    body = without_nested_definitions(body) if body.includes?("fn") || body.includes?("test")

    # Matches arrive in source order. Count newlines once, up to each
    # retained call, without building a character array or a line index.
    cursor = 0
    line = start_line
    bytes = body.to_slice
    body.scan(CALL_REGEX) do |match|
      root = match[2]
      next if root == "std" || KEYWORDS.includes?(root)
      name = match.byte_end(1) == match.byte_end(2) ? root : match[1]
      name = name.delete(&.ascii_whitespace?) if name.each_byte.any? { |b| b <= 32 }
      next unless seen.add?(name)

      offset = match.byte_begin(0)
      while cursor < offset
        line += 1 if bytes[cursor] == '\n'.ord
        cursor += 1
      end
      entries << {name, file_path, line}
    end
    entries
  end

  # A local container may define its own functions and tests. Neither those
  # declarations nor their calls belong to the enclosing function.
  private def without_nested_definitions(body : String) : String
    chars = nil.as(Array(Char)?)
    stop = -1
    body.scan(NESTED_DECLARATION) do |match|
      start = match.begin(0)
      next if start <= stop
      code = chars ||= body.chars
      open = match.end(0) - 1
      if code[open] == '{'
        stop = find_matching(code, open, '{', '}') || next
      else
        paren = find_matching(code, open, '(', ')') || next
        # Mask the whole signature, including type expressions in prototypes.
        finish = signature_end(code, paren + 1, nil) || paren
        stop = code[finish] == '{' ? (find_matching(code, finish, '{', '}') || paren) : finish
      end
      (start..stop).each { |i| code[i] = ' ' unless code[i] == '\n' }
    end
    chars ? masked_string(chars, body.bytesize) : body
  end

  # ---- structural primitives (Array(Char), O(1) indexing) ------------------

  # Yield disjoint ranges after consuming each token so the caller can
  # mask in place. A Zig quoted literal cannot span a newline, even after
  # a backslash. Recover on that line when scanning incomplete source.
  private def each_mask(chars : Array(Char), &)
    i = 0
    while i < chars.size
      start = i
      ch = chars[i]
      i += 1
      if (ch == '/' || ch == '\\') && chars[i]? == ch
        while i < chars.size && chars[i] != '\n'
          i += 1
        end
      elsif ch == '\'' || ch == '"'
        if ch == '"' && start > 0 && chars[start - 1] == '@'
          if finish = plain_quoted_identifier_close(chars, start)
            i = finish + 1
            next
          end
        end
        while i < chars.size && chars[i] != '\n'
          current = chars[i]
          i += 1
          break if current == ch
          i += 1 if current == '\\' && i < chars.size && chars[i] != '\n'
        end
      else
        next
      end

      # A line comment, multiline string or unfinished quote can consume
      # the CR before LF. Leave both characters of the line ending intact.
      stop = i
      stop -= 1 if chars[i]? == '\n' && chars[i - 1] == '\r'
      yield start, stop - start, ch == '"'
    end
  end

  # Zig also uses `@"name"` for identifiers that would otherwise be a
  # keyword. Preserve plain identifier contents so function indexing can
  # resolve them; ordinary string literals remain blanked as before.
  private def plain_quoted_identifier_close(chars : Array(Char), quote : Int32) : Int32?
    index = quote + 1
    while index < chars.size && (chars[index].ascii_alphanumeric? || chars[index] == '_' || chars[index] == '-')
      index += 1
    end

    return if index == quote + 1 || index >= chars.size
    chars[index] == '"' ? index : nil
  end

  # Find the index of the delimiter matching the opener at `open_index`.
  # Returns nil on imbalance. Operates on the already-stripped char array so
  # braces inside strings/comments are gone.
  def find_matching(chars : Array(Char), open_index : Int32, open : Char, close : Char) : Int32?
    depth = 0
    i = open_index
    n = chars.size
    while i < n
      ch = chars[i]
      if ch == open
        depth += 1
      elsif ch == close
        depth -= 1
        return i if depth == 0
      end
      i += 1
    end
    nil
  end

  # A signature can contain initializers inside type expressions and
  # anonymous containers with optional backing types, e.g. union(enum).
  # Only a brace outside those expressions starts the function body.
  def function_body_open(chars : Array(Char), from : Int32, pairs : Hash(Int32, Int32)? = nil) : Int32?
    finish = signature_end(chars, from, pairs)
    finish if finish && chars[finish] == '{'
  end

  private def signature_end(chars : Array(Char), from : Int32, pairs : Hash(Int32, Int32)?) : Int32?
    i = from
    type_args = nil.as(Int32?)
    while i < chars.size
      ch = chars[i]
      case ch
      when '(', '['
        close = pairs ? pairs[i]? : find_matching(chars, i, ch, ch == '(' ? ')' : ']')
        return unless close
        type_args = ch == '(' ? i : nil
        i = close
      when '{'
        return i unless container_keyword_before?(chars, type_args || i)
        close = pairs ? pairs[i]? : find_matching(chars, i, '{', '}')
        return unless close
        i = close
        type_args = nil
      when ';'
        return i
      when '}'
        return
      else
        type_args = nil unless ch.whitespace?
      end
      i += 1
    end
    nil
  end

  CONTAINER_KEYWORDS = %w[struct enum union opaque error]

  # Avoid allocating a slice and joining the return type for every fn.
  private def container_keyword_before?(chars : Array(Char), pos : Int32) : Bool
    last = pos - 1
    while last >= 0 && chars[last].whitespace?
      last -= 1
    end
    return false if last < 0
    first = last
    while first > 0 && (chars[first - 1].ascii_alphanumeric? || chars[first - 1] == '_')
      first -= 1
    end
    size = last - first + 1
    CONTAINER_KEYWORDS.any? do |word|
      word.bytesize == size && size.times.all? { |i| chars[first + i].ord == word.byte_at(i) }
    end
  end

  # Character offsets in Zig analyzer matches are resolved against this
  # newline index rather than rescanning every character before each match.
  # Entries are zero-based offsets of the first character on each line.
  def line_starts(chars : Array(Char)) : Array(Int32)
    starts = [0] of Int32
    chars.each_with_index do |char, index|
      starts << index + 1 if char == '\n'
    end
    starts
  end

  def line_at(starts : Array(Int32), offset : Int32) : Int32
    target = offset < 0 ? 0 : offset
    low = 0
    high = starts.size
    while low < high
      middle = (low + high) // 2
      if starts[middle] <= target
        low = middle + 1
      else
        high = middle
      end
    end
    low
  end

  def line_at(chars : Array(Char), offset : Int32) : Int32
    count = 1
    i = 0
    limit = offset > chars.size ? chars.size : offset
    while i < limit
      count += 1 if chars[i] == '\n'
      i += 1
    end
    count
  end

  # Line counter for an isolated `Regex::MatchData#begin` lookup. Hot scanner
  # paths use the prepared newline index; this allocation-free overload stays
  # useful to occasional callers. `#begin` is a CHAR index, so convert it to a
  # byte offset before walking to handle multi-byte text correctly.
  def line_at(text : String, offset : Int32) : Int32
    limit = text.char_index_to_byte_index(offset) || text.bytesize
    count = 1
    i = 0
    text.each_byte do |b|
      break if i >= limit
      count += 1 if b == 0x0A_u8
      i += 1
    end
    count
  end

  # Markers that force a full `strip_comments` walk. `//` is the line/doc
  # comment opener; `\\` is the multiline string opener; `'` opens a char
  # literal. A lone `/` (route paths) does NOT force a walk.
  private def strip_comments_needed?(source : String) : Bool
    source.includes?("//") || source.includes?("\\\\") || source.includes?("'")
  end

  # Markers that force a full `strip_non_code` walk. Adds `"` (string
  # contents blanked) on top of the comment/char/multiline markers.
  private def strip_non_code_needed?(source : String) : Bool
    strip_comments_needed?(source) || source.includes?('"')
  end
end
