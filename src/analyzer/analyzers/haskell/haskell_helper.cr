require "../../../miniparsers/haskell_source_index"
require "../../../models/analyzer"

module Analyzer::Haskell
  # Shared helpers for the Haskell framework analyzers (Scotty, Servant).
  module Helper
    extend self

    def source_index(content : String) : Noir::HaskellSourceIndex
      Noir::HaskellSourceIndex.new(strip_haskell_comments(content))
    end

    # Blank out `--` line comments and nested `{- -}` block comments while
    # PRESERVING newlines/offsets, so a multi-line comment doesn't collapse
    # lines and shift every later endpoint's reported line number.
    def strip_haskell_comments(text : String) : String
      return text unless text.includes?("--") || text.includes?("{-")

      bytes = text.to_slice
      size = bytes.size
      result = String::Builder.new(size)
      i = 0
      brace_depth = 0
      in_string = false

      while i < size
        b = bytes[i]

        if in_string
          if b == '\\'.ord && i + 1 < size
            result.write_byte(b)
            result.write_byte(bytes[i + 1])
            i += 2
            next
          elsif b == '"'.ord
            in_string = false
            result.write_byte(b)
            i += 1
            next
          else
            result.write_byte(b)
            i += 1
            next
          end
        end

        if brace_depth == 0
          # Skip Haskell Char literals like `'"'` or `'\"'` so a double quote
          # inside single quotes does not toggle `in_string` for the rest of
          # the file. A `'` attached to an identifier (`foo'`) is a prime.
          if b == '\''.ord && (i == 0 || !identifier_byte?(bytes[i - 1]))
            if i + 3 < size && bytes[i + 1] == '\\'.ord && bytes[i + 3] == '\''.ord
              result.write(bytes[i, 4])
              i += 4
              next
            elsif i + 2 < size && bytes[i + 1] != '\''.ord && bytes[i + 1] != '['.ord && bytes[i + 2] == '\''.ord
              result.write(bytes[i, 3])
              i += 3
              next
            end
          end

          if b == '"'.ord
            in_string = true
            result.write_byte(b)
            i += 1
            next
          end
        end

        if i + 1 < size && b == '{'.ord && bytes[i + 1] == '-'.ord
          brace_depth += 1
          result << "  "
          i += 2
          while i < size && brace_depth > 0
            if i + 1 < size && bytes[i] == '-'.ord && bytes[i + 1] == '}'.ord
              brace_depth -= 1
              result << "  "
              i += 2
            elsif i + 1 < size && bytes[i] == '{'.ord && bytes[i + 1] == '-'.ord
              brace_depth += 1
              result << "  "
              i += 2
            else
              result.write_byte(bytes[i] == '\n'.ord ? '\n'.ord.to_u8 : ' '.ord.to_u8)
              i += 1
            end
          end
          next
        end

        if brace_depth == 0 && i + 1 < size && b == '-'.ord && bytes[i + 1] == '-'.ord
          # Per Haskell 2010 §2.3, `--` starts a comment only when it is a
          # maximal sequence of `-` not adjacent to another symbol character
          # (so operators like `-->`, `<--`, `!--` are preserved).
          prev_is_sym = i > 0 && haskell_symbol_byte?(bytes[i - 1])
          k = i + 2
          while k < size && bytes[k] == '-'.ord
            k += 1
          end
          next_is_sym = k < size && haskell_symbol_byte?(bytes[k])

          if prev_is_sym || next_is_sym
            result.write(bytes[i, k - i])
            i = k
            next
          end

          i = k
          while i < size && bytes[i] != '\n'.ord
            i += 1
          end
          next
        end

        result.write_byte(b)
        i += 1
      end

      result.to_s
    end

    private def identifier_byte?(b : UInt8) : Bool
      (b >= 'a'.ord && b <= 'z'.ord) ||
        (b >= 'A'.ord && b <= 'Z'.ord) ||
        (b >= '0'.ord && b <= '9'.ord) ||
        b == '_'.ord || b == '\''.ord
    end

    # Haskell ASCII symbol characters excluding `-` itself.
    private def haskell_symbol_byte?(b : UInt8) : Bool
      case b
      when '!'.ord, '#'.ord, '$'.ord, '%'.ord, '&'.ord, '*'.ord, '+'.ord,
           '.'.ord, '/'.ord, '<'.ord, '='.ord, '>'.ord, '?'.ord, '@'.ord,
           '\\'.ord, '^'.ord, '|'.ord, '~'.ord, ':'.ord
        true
      else
        false
      end
    end
  end
end
