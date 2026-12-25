require "../models/endpoint"
require "./callee_extractor_base"

module Noir::HaskellCalleeExtractor
  extend self
  include Noir::CalleeExtractorBase

  alias FunctionBody = NamedTuple(name: String, body: String, path: String, start_line: Int32)

  RESERVED = Set{
    "as", "case", "class", "data", "default", "deriving", "do", "else",
    "family", "forall", "foreign", "hiding", "if", "import", "in",
    "infix", "infixl", "infixr", "instance", "let", "module", "newtype",
    "of", "qualified", "then", "type", "where",
    "return", "pure", "fmap", "map", "filter", "foldl", "foldr", "id",
    "const", "show", "read", "print", "putStrLn", "length", "null",
    "not", "and", "or", "maybe", "either", "fst", "snd",
  }

  # No trailing `\b` on the captured name. `\b` after `[A-Za-z0-9_']*` is
  # redundant whenever the name ends in a word character (the greedy class
  # has already consumed every one of them), and it is *unsatisfiable* when
  # the name ends in a prime: `\b` would demand a word character after the
  # `'` while the lookahead demands whitespace / EOL / `(`. So the only
  # thing it ever did was force `go'` to backtrack down to `go` — or, with
  # the lookahead, fail to match at all.
  QUALIFIED_CALL_REGEX = /(?<![A-Za-z0-9_'.])((?:[A-Z][A-Za-z0-9_']*\.)+[a-z_][A-Za-z0-9_']*)(?![A-Za-z0-9_'])/
  STATEMENT_CALL_REGEX = /^\s*([a-z_][A-Za-z0-9_']*)(?=\s|$|\()/
  BIND_CALL_REGEX      = /(?:<-|=)\s*([a-z_][A-Za-z0-9_']*)(?=\s|$|\()/
  DOLLAR_CALL_REGEX    = /\$\s*([a-z_][A-Za-z0-9_']*)(?=\s|$|\()/
  PAREN_CALL_REGEX     = /[(,]\s*([a-z_][A-Za-z0-9_']*)(?=\s|$|\()/
  BRANCH_CALL_REGEX    = /(?:->|\bthen\b|\belse\b)\s*([a-z_][A-Za-z0-9_']*)(?=\s|$|\()/

  def function_bodies(content : String, file_path : String) : Array(FunctionBody)
    cleaned = strip_non_code(content)
    lines = cleaned.lines
    results = [] of FunctionBody
    index = 0

    while index < lines.size
      line = lines[index]
      match = line.match(/^([a-z_][A-Za-z0-9_']*).*=/)
      unless match
        index += 1
        next
      end

      name = match[1]
      if skip_callee?(name)
        index += 1
        next
      end

      # Find the definition `=`, skipping comparison/arrow operators that also
      # contain `=` (`==`, `>=`, `<=`, `/=`, `=>`, `=<<`). Otherwise a guard such
      # as `f x | x == 0 = ...` would split on the `==` and mis-extract the body.
      equals_index = definition_equals_index(line)
      unless equals_index
        index += 1
        next
      end

      # A `::` before the `=` marks a type signature (`foo :: (C a) => a`), not a
      # definition. Only inspect the head; an inline annotation in the body
      # (e.g. `apiSwagger = toSwagger (Proxy :: Proxy API)`) is a real binding.
      if line.byte_slice(0, equals_index).includes?("::")
        index += 1
        next
      end

      body_lines = [equals_index + 1 < line.bytesize ? line.byte_slice(equals_index + 1) : ""]
      start_line = index + 1
      cursor = index + 1

      while cursor < lines.size
        next_line = lines[cursor]
        break if top_level_declaration?(next_line) && !same_function_equation?(next_line, name)

        body_lines << next_line
        cursor += 1
      end

      results << {
        name:       name,
        body:       body_lines.join("\n"),
        path:       file_path,
        start_line: start_line,
      }
      index = cursor
    end

    results
  end

  def callees_for_body(body : String, file_path : String, start_line : Int32) : Array(Entry)
    entries = [] of Entry
    stripped_body = strip_non_code(body)

    stripped_body.each_line.with_index do |line, offset|
      scan_line(line, file_path, start_line + offset, entries)
    end

    entries.uniq
  end

  private def scan_line(line : String, file_path : String, line_number : Int32, entries : Array(Entry))
    candidates = [] of Tuple(Int32, String)

    scan_candidates(line, QUALIFIED_CALL_REGEX, candidates)
    scan_statement_candidates(line, candidates)
    scan_candidates(line, BIND_CALL_REGEX, candidates)
    scan_candidates(line, DOLLAR_CALL_REGEX, candidates)
    scan_candidates(line, PAREN_CALL_REGEX, candidates)
    scan_candidates(line, BRANCH_CALL_REGEX, candidates)

    candidates.sort_by! { |position, _| position }
    candidates.each do |_, name|
      next if skip_callee?(name)

      entries << {name, file_path, line_number}
    end
  end

  private def scan_statement_candidates(line : String, candidates : Array(Tuple(Int32, String)))
    line.scan(STATEMENT_CALL_REGEX) do |match|
      position = match.begin(1) || 0
      name = match[1]
      next if assignment_lhs?(line, position, name)

      candidates << {position, name}
    end
  end

  private def assignment_lhs?(line : String, position : Int32, name : String) : Bool
    rest = line[(position + name.size)..]? || ""
    !!rest.match(/\A\s*(?:<-|=|::)/)
  end

  private def top_level_declaration?(line : String) : Bool
    stripped = line.strip
    return false if stripped.empty?
    return false if line[0].whitespace?

    return true if stripped.match(/^(?:module|import|data|newtype|type|class|instance)\b/)
    !!stripped.match(/^[A-Za-z_][A-Za-z0-9_']*\b.*(?:=|::)/)
  end

  private def same_function_equation?(line : String, name : String) : Bool
    # Avoid recompiling a regex per top-level line; check exact prefix,
    # identifier boundary (primes included), and a real binding `=`.
    return false unless line.starts_with?(name)
    if next_byte = line.byte_at?(name.bytesize)
      return false if identifier_byte?(next_byte)
    end
    !definition_equals_index(line).nil?
  end

  # Byte index of the binding `=`, skipping operators that merely contain `=`
  # (`==`, `>=`, `<=`, `/=`, `!=`, `=>`, `=<<`). Returns nil when the line has no
  # standalone definition `=` (e.g. it is only a comparison expression).
  private def definition_equals_index(line : String) : Int32?
    bytes = line.to_slice
    size = bytes.size
    index = 0
    while index < size
      if bytes[index] == '='.ord
        prev = index > 0 ? bytes[index - 1] : ' '.ord.to_u8
        nxt = index + 1 < size ? bytes[index + 1] : ' '.ord.to_u8
        unless prev == '='.ord || prev == '<'.ord || prev == '>'.ord || prev == '/'.ord || prev == '!'.ord ||
               nxt == '='.ord || nxt == '>'.ord || nxt == '<'.ord
          return index
        end
      end
      index += 1
    end
    nil
  end

  private def identifier_byte?(b : UInt8) : Bool
    (b >= 'a'.ord && b <= 'z'.ord) ||
      (b >= 'A'.ord && b <= 'Z'.ord) ||
      (b >= '0'.ord && b <= '9'.ord) ||
      b == '_'.ord || b == '\''.ord
  end

  private def haskell_symbol_char?(char : Char) : Bool
    case char
    when '!', '#', '$', '%', '&', '*', '+', '.', '/', '<', '=', '>', '?', '@', '\\', '^', '|', '~', ':'
      true
    else
      false
    end
  end

  private def skip_callee?(name : String) : Bool
    return true if name.empty?
    return true if name == "_"

    RESERVED.includes?(name.split('.').last)
  end

  def strip_non_code(source : String, quotes : Array(Tuple(Int32, Int32))? = nil) : String
    lexical_code(source, quotes) { }
  end

  # Both views share a lexer. A comment marker in a quasiquote is data,
  # even when the closing |] sits later on the very same line.
  def source_views(source : String, quotes : Array(Tuple(Int32, Int32))? = nil) : Tuple(String, String)
    spans = [] of Tuple(Int32, Int32)
    code = lexical_code(source, quotes) { |start, finish| spans << {start, finish} }
    spans.concat(quotes) if quotes
    return {code, source} if spans.empty?

    text = source.chars
    spans.each do |start, finish|
      (start...finish).each { |i| text[i] = ' ' unless text[i] == '\n' }
    end
    {code, text.join}
  end

  # Scans over an `Array(Char)` rather than `String#[](Int)`: integer indexing
  # is O(n) on a string that is not single-byte-optimizable (any non-ASCII
  # character — e.g. an em-dash in a comment), which made this per-character
  # loop O(n²) and able to hang the scan on a large file.
  private def lexical_code(source : String, quotes : Array(Tuple(Int32, Int32))?, &) : String
    unless source.includes?("--") || source.includes?("{-") ||
           source.includes?('"') || source.includes?('\'') || source.includes?('|')
      return source
    end

    chars = source.chars
    index = 0
    stripped = String::Builder.new(source.bytesize)

    while index < chars.size
      char = chars[index]

      if index + 1 < chars.size && char == '-' && chars[index + 1] == '-'
        prev_is_sym = index > 0 && haskell_symbol_char?(chars[index - 1])
        k = index + 2
        while k < chars.size && chars[k] == '-'
          k += 1
        end
        next_is_sym = k < chars.size && haskell_symbol_char?(chars[k])
        if prev_is_sym || next_is_sym
          while index < k
            stripped << chars[index]
            index += 1
          end
          next
        end
        finish = append_blanks_until_line_end(stripped, chars, index)
        yield index, finish
        index = finish
        next
      end

      if index + 1 < chars.size && char == '{' && chars[index + 1] == '-'
        finish = skip_block_comment(chars, index)
        yield index, finish
        append_blanks(stripped, chars, index, finish)
        index = finish
        next
      end

      if char == '"'
        finish = skip_string(chars, index)
        append_blanks(stripped, chars, index, finish)
        index = finish
        next
      end

      if char == '\'' && char_literal_start?(chars, index)
        finish = skip_char(chars, index)
        append_blanks(stripped, chars, index, finish)
        index = finish
        next
      end

      if quasiquote_start?(chars, index)
        finish = skip_quasiquote(chars, index)
        quotes.try(&.push({index, finish})) if chars[finish - 2] == '|' && chars[finish - 1] == ']'
        append_blanks(stripped, chars, index, finish)
        index = finish
        next
      end

      stripped << char
      index += 1
    end

    stripped.to_s
  end

  private def char_literal_start?(chars : Array(Char), start : Int32) : Bool
    return false if start + 2 >= chars.size
    return false if chars[start + 1] == '['

    # A `'` glued to the end of an identifier is a prime — part of the name
    # (`go'`, `xs''`), never the opening of a char literal. Haskell char
    # literals (`'a'`, `'\n'`, `'\''`, `'\1234'`) are always preceded by
    # whitespace or a delimiter. Without this, `xs' <- go' 1` matched the
    # <= 8 character heuristic and everything from the prime on `xs` to the
    # prime on `go` was masked away: `go'` vanished and the leftover `xs`
    # was reported as a phantom callee.
    return false if start > 0 && identifier_char?(chars[start - 1])

    finish = skip_char(chars, start)
    return false if finish >= chars.size
    finish - start <= 8
  end

  # Characters that may appear *inside* a Haskell identifier, prime included.
  private def identifier_char?(char : Char) : Bool
    char.alphanumeric? || char == '_' || char == '\''
  end

  private def append_blanks_until_line_end(stripped : String::Builder, chars : Array(Char), start : Int32) : Int32
    index = start
    while index < chars.size && chars[index] != '\n'
      stripped << ' '
      index += 1
    end
    index
  end

  private def skip_block_comment(chars : Array(Char), start : Int32) : Int32
    index = start + 2
    depth = 1
    while index < chars.size && depth > 0
      if index + 1 < chars.size && chars[index] == '{' && chars[index + 1] == '-'
        depth += 1
        index += 2
      elsif index + 1 < chars.size && chars[index] == '-' && chars[index + 1] == '}'
        depth -= 1
        index += 2
      else
        index += 1
      end
    end
    index
  end

  private def skip_string(chars : Array(Char), start : Int32) : Int32
    index = start + 1
    while index < chars.size
      if chars[index] == '\\' && index + 1 < chars.size
        index += 2
        next
      end
      return index + 1 if chars[index] == '"'

      index += 1
    end
    chars.size
  end

  private def skip_char(chars : Array(Char), start : Int32) : Int32
    index = start + 1
    while index < chars.size
      if chars[index] == '\\' && index + 1 < chars.size
        index += 2
        next
      end
      return index + 1 if chars[index] == '\''

      index += 1
    end
    chars.size
  end

  private def quasiquote_start?(chars : Array(Char), start : Int32) : Bool
    return false unless chars[start] == '['

    index = start + 1
    return false unless chars[index]? && (chars[index].ascii_letter? || chars[index] == '_')

    while index < chars.size && (chars[index].alphanumeric? || chars[index] == '_' || chars[index] == '\'')
      index += 1
    end

    index < chars.size && chars[index] == '|'
  end

  private def skip_quasiquote(chars : Array(Char), start : Int32) : Int32
    index = start + 1
    while index + 1 < chars.size
      return index + 2 if chars[index] == '|' && chars[index + 1] == ']'

      index += 1
    end
    chars.size
  end
end
