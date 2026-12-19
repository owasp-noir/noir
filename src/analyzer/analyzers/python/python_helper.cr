require "../../../utils/line_comment"
# `Analyzer` must be the class before this file opens it as a namespace.
require "../../../models/analyzer"

module Analyzer::Python
  # Shared path helpers for the Python framework analyzers. Kept
  # framework-agnostic so each analyzer can opt in without duplicating
  # the slash-collapse / leading-slash conventions.
  module Helper
    extend self

    # Collapse repeated slashes and ensure a single leading slash.
    def normalize_path(path : ::String) : ::String
      Noir::URLPath.normalize(path, collapse: true)
    end

    # `line` up to its first `#` outside a single-line quoted string.
    # Per-line like `python_delimiter_delta`: a line inside a multi-line
    # triple-quoted string is not recognised as such.
    def strip_python_comment(line : ::String) : ::String
      Noir::LineComment.strip(line, '#')
    end

    def normalized_join(prefix : ::String, path : ::String) : ::String
      Noir::URLPath.join(prefix, path, :collapsed)
    end

    # For each line, whether its first character sits inside a
    # triple-quoted string (i.e. a docstring opened on an earlier line).
    # A single linear scan tracks the open/close `"""`/`'''` delimiters at
    # file scope; single-line strings and `#` comments are skipped so a
    # stray `"""` inside them doesn't flip the state.
    #
    # Python API docs routinely spell a full worked example inside a
    # docstring — Superset's `superset_core/rest_api/decorators.py` shows
    # a `class MyExtensionAPI(RestApi)` with `@expose("/hello")` in prose —
    # and a line-oriented route scanner reads those as real routes.
    def docstring_line_flags(lines : Array(::String)) : Array(Bool)
      flags = Array(Bool).new(lines.size, false)
      in_triple = false
      triple_char = 0_u8
      lines.each_with_index do |line, idx|
        flags[idx] = in_triple
        i = 0
        # Python's lexical punctuation is ASCII, so scan the UTF-8 bytes
        # directly instead of allocating a Char array for every source line.
        bytes = line.to_slice
        size = bytes.size
        while i < size
          c = bytes[i]
          if in_triple
            if c == '\\'.ord
              # A quote escaped inside a triple-quoted string is content,
              # even when it begins a delimiter-shaped run.
              i += 2
              next
            elsif c == triple_char && i + 2 < size && bytes[i + 1] == triple_char && bytes[i + 2] == triple_char
              in_triple = false
              i += 3
              next
            end
            i += 1
          elsif c == '#'.ord
            break # comment runs to end of line
          elsif c == '"'.ord || c == '\''.ord
            if i + 2 < size && bytes[i + 1] == c && bytes[i + 2] == c
              in_triple = true
              triple_char = c
              i += 3
              next
            end
            # Single-line string: skip to its closing quote, consuming a
            # backslash and whatever follows it. An escape FLAG, not a
            # one-character lookback: a lookback cannot tell an escaped
            # quote from an escaped BACKSLASH followed by a quote.
            i += 1
            while i < size
              if bytes[i] == '\\'.ord
                i += 2
                next
              end
              break if bytes[i] == c
              i += 1
            end
            i += 1
          else
            i += 1
          end
        end
      end
      flags
    end

    PYTHON_STRING_PIECE_RE = /\A\s*(?:[rR][fF]|[fF][rR]|[rRfFuU])?(?:"""((?:\\.|[^\\])*?)"""|'''((?:\\.|[^\\])*?)'''|'((?:\\.|[^'\\])*)'|"((?:\\.|[^"\\])*)")/

    # The leading string literal of `expression`, with Python's implicit
    # concatenation joined (`r"^a/" r"b/"` is one pattern) and a
    # parenthesised group of literals unwrapped (`(r"^a/" r"b/")`).
    def extract_python_string(expression : ::String) : ::String?
      python_string_with_status(expression)[0]
    end

    def python_string_with_status(expression : ::String) : Tuple(::String?, Bool)
      rest = expression.strip
      interpolated = false
      parens = 0
      while rest.starts_with?('(')
        rest = rest[1..].lstrip
        parens += 1
      end
      value = String::Builder.new
      found_literal = false
      while piece = rest.match(PYTHON_STRING_PIECE_RE)
        interpolated ||= piece[0].lstrip.matches?(/\A(?:f|rf|fr)/i) && piece[0].matches?(/(?<!\{)\{(?!\{)/)
        value << (piece[1]? || piece[2]? || piece[3]? || piece[4]? || "")
        found_literal = true
        rest = rest[piece[0].size..]
      end
      return {nil, false} unless found_literal
      # Every opened `(` must close right after the literals; anything else
      # (`("a", b)`, `("a" % x)`) is not a plain string.
      parens.times do
        rest = rest.lstrip
        return {nil, false} unless rest.starts_with?(')')
        rest = rest[1..]
      end
      {value.to_s, interpolated || !rest.blank?}
    end

    # `alias=` renames a parameter on the wire. Every Pydantic-backed Python
    # framework Noir supports spells it the same way — FastAPI's
    # `Header(alias=...)` / `Query(alias=...)`, django-ninja's identical
    # forms, and a `Field(alias=...)` on the body model behind either. With
    # the alias in force the identifier is no longer a name the app answers
    # to, so reporting it hands the next stage (cURL, OpenAPI, a DAST
    # import) a header or field the target rejects.
    #
    # Callers gate on having seen a real parameter-class call first, so a
    # default that merely contains the text `alias=` (`mode: str =
    # "alias=1"`) never reaches here. This scanner also skips quoted values
    # and comments so an alias mention inside `description="..."` is ignored.
    def declared_alias(declaration : ::String) : ::String?
      return unless declaration.includes?("alias")

      alias_name = nil
      validation_name = nil
      quote = 0_u8
      triple = false
      escaped = false
      bytes = declaration.to_slice
      i = 0
      while i < bytes.size
        byte = bytes[i]
        if quote != 0_u8
          if escaped
            escaped = false
          elsif byte == '\\'.ord
            escaped = true
          elsif triple
            if byte == quote && bytes[i + 1]? == byte && bytes[i + 2]? == byte
              quote = 0_u8
              triple = false
              i += 2
            end
          elsif byte == quote
            quote = 0_u8
          end
        elsif byte == '#'.ord
          break
        elsif byte == '"'.ord || byte == '\''.ord
          quote = byte
          if bytes[i + 1]? == byte && bytes[i + 2]? == byte
            triple = true
            i += 2
          end
        elsif byte.unsafe_chr.ascii_letter? || byte == '_'.ord
          start = i
          i += 1
          while i < bytes.size && (bytes[i].unsafe_chr.ascii_alphanumeric? || bytes[i] == '_'.ord)
            i += 1
          end
          token = declaration.byte_slice(start, i - start)
          if token == "alias" || token == "validation_alias"
            value_start = i
            while value_start < bytes.size && bytes[value_start].unsafe_chr.ascii_whitespace?
              value_start += 1
            end
            if bytes[value_start]? == '='.ord
              if piece = PYTHON_STRING_PIECE_RE.match(declaration.byte_slice(value_start + 1))
                value, dynamic = python_string_with_status(piece[0])
                if value && !dynamic && !value.empty?
                  if token == "validation_alias"
                    validation_name ||= value
                  else
                    alias_name ||= value
                  end
                end
              end
            end
          end
          next
        end
        i += 1
      end
      validation_name || alias_name
    end
  end
end
