require "../models/endpoint"
require "./callee_extractor_base"
require "../minilexers/php_lexer"
require "../utils/char_offsets"

module Noir::PhpCalleeExtractor
  extend self
  include Noir::CalleeExtractorBase

  RESERVED = Set{
    "array", "catch", "class", "clone", "declare", "die", "echo",
    "elseif", "empty", "eval", "exit", "fn", "for", "foreach",
    "function", "global", "if", "include", "include_once", "isset",
    "list", "match", "print", "require", "require_once", "return",
    "static", "switch", "throw", "trait", "try", "unset", "use", "while",
  }

  CLASS_PROPERTY_CALL_REGEX = /(\\?[A-Za-z_\x{80}-\x{10ffff}][\w\x{80}-\x{10ffff}]*(?:\\[A-Za-z_\x{80}-\x{10ffff}][\w\x{80}-\x{10ffff}]*)*::\$[\w\x{80}-\x{10ffff}]+(?:\s*\??->\s*[A-Za-z_\x{80}-\x{10ffff}][\w\x{80}-\x{10ffff}]*\s*(?:\(\s*\))?)*\s*\??->\s*[A-Za-z_\x{80}-\x{10ffff}][\w\x{80}-\x{10ffff}]*)\s*\(/
  OBJECT_CALL_REGEX         = /(?<!:)(\$[A-Za-z_\x{80}-\x{10ffff}][\w\x{80}-\x{10ffff}]*(?:\s*\??->\s*[A-Za-z_\x{80}-\x{10ffff}][\w\x{80}-\x{10ffff}]*\s*(?:\(\s*\))?)*\s*\??->\s*[A-Za-z_\x{80}-\x{10ffff}][\w\x{80}-\x{10ffff}]*)\s*\(/
  STATIC_CALL_REGEX         = /(\\?[A-Za-z_\x{80}-\x{10ffff}][\w\x{80}-\x{10ffff}]*(?:\\[A-Za-z_\x{80}-\x{10ffff}][\w\x{80}-\x{10ffff}]*)*(?:::[A-Za-z_\x{80}-\x{10ffff}][\w\x{80}-\x{10ffff}]*)+)\s*\(/
  BARE_CALL_REGEX           = /(?<![>\w\x{80}-\x{10ffff}:$\\])(\\?[A-Za-z_\x{80}-\x{10ffff}][\w\x{80}-\x{10ffff}]*(?:\\[A-Za-z_\x{80}-\x{10ffff}][\w\x{80}-\x{10ffff}]*)*)\s*\(/

  # `body` is a fragment of PHP code (a method or closure body) unless
  # `php_mode` is false, for a whole file that may open with markup.
  def callees_for_body(body : String, file_path : String, start_line : Int32, php_mode : Bool = true) : Array(Entry)
    entries = [] of Entry
    code_lines(body, php_mode) do |line, index, code, offset|
      scan_line(line, file_path, start_line + index, entries, code, offset)
    end
    return entries.uniq! if entries.size <= 16
    # A Set keeps only keys; Array#uniq! stores each large tuple twice.
    seen = Set(Entry).new(initial_capacity: entries.size)
    entries.select! { |entry| seen.add?(entry) }
  end

  # `content` with `//`, `#` and `/* */` comments (docblocks too) blanked,
  # string literals and `#[Attribute]`s kept, and every line in place.
  def strip_comments(content : String) : String
    Noir::PhpLexer.new(content).without_comments(keep_docblocks: false)
  end

  # The lines of `body` with strings, comments, heredocs and attributes
  # blanked, so a call written inside any of them (a multi-line SQL literal,
  # a heredoc template) is not a callee.
  private def code_lines(body : String, php_mode : Bool, & : String, Int32, String, Int32 ->) : Nil
    lexer = Noir::PhpLexer.new(body, php_mode: php_mode)
    masked = lexer.masked
    i = 0
    while i + 1 < masked.size
      if masked[i] == '#' && masked[i + 1] == '[' && (close = lexer.matching_delimiter(i + 1))
        (i..close).each { |k| masked[k] = ' ' unless masked[k].in?('\n', '\r') }
        i = close
      end
      i += 1
    end
    code = masked.join
    if code.matches?(/\bfunction\b/i)
      offsets = Noir::CharOffsets.new(code)
      code.scan(/\bfunction\s*&?\s*([A-Za-z_\x{80}-\x{10ffff}][\w\x{80}-\x{10ffff}]*)\s*\(/i) do |match|
        masked.fill(' ', offsets.begin(match, 1), offsets.end(match, 1) - offsets.begin(match, 1))
      end
      code = masked.join
    end
    bytes = code.to_slice
    first = 0
    pos = 0
    line = 0
    while pos < bytes.size
      if bytes[pos].in?(10, 13)
        yield code.byte_slice(first, pos - first), line, code, first
        pos += 1 if bytes[pos] == 13 && bytes[pos + 1]? == 10
        first = pos + 1
        line += 1
      end
      pos += 1
    end
    yield code.byte_slice(first, bytes.size - first), line, code, first
  end

  private def scan_line(line : String, file_path : String, line_number : Int32, entries : Array(Entry), code : String, offset : Int32)
    # All four call patterns require `(` after the callee name. Pure
    # assignment / property lines cannot produce a callee.
    return unless line.includes?('(')

    if line.includes?("::") || line.includes?("->")
      line.scan(CLASS_PROPERTY_CALL_REGEX) do |match|
        next if callable_reference?(code, offset + match.byte_end(0))
        name = normalize_call(match[1])
        next if skip_callee?(name)

        entries << {name, file_path, line_number}
      end

      if line.includes?("->")
        line.scan(OBJECT_CALL_REGEX) do |match|
          next if callable_reference?(code, offset + match.byte_end(0))
          name = normalize_call(match[1])
          next if skip_callee?(name)

          entries << {name, file_path, line_number}
        end
      end

      if line.includes?("::")
        line.scan(STATIC_CALL_REGEX) do |match|
          next if callable_reference?(code, offset + match.byte_end(0))
          name = normalize_call(match[1])
          next if skip_callee?(name)

          entries << {name, file_path, line_number}
        end
      end

      if line.includes?("->")
        line.scan(/(?:\A\s*|\)\s*)->\s*([A-Za-z_\x{80}-\x{10ffff}][\w\x{80}-\x{10ffff}]*)\s*\(/) do |match|
          next if callable_reference?(code, offset + match.byte_end(0))
          method = match[1]
          chained = "->#{method}"
          next if skip_callee?(method)
          next if entries.any? { |n, _, l| l == line_number && (n == chained || n.ends_with?(chained)) }

          entries << {chained, file_path, line_number}
        end
      end
    end

    line.scan(BARE_CALL_REGEX) do |match|
      next if callable_reference?(code, offset + match.byte_end(0))
      name = match[1]
      next if skip_callee?(name)

      entries << {name, file_path, line_number}
    end
  end

  private def callable_reference?(line : String, pos : Int32) : Bool
    bytes = line.to_slice
    while pos < bytes.size && bytes[pos].unsafe_chr.ascii_whitespace?
      pos += 1
    end
    return false unless bytes[pos]? == 46 && bytes[pos + 1]? == 46 && bytes[pos + 2]? == 46
    pos += 3
    while pos < bytes.size && bytes[pos].unsafe_chr.ascii_whitespace?
      pos += 1
    end
    bytes[pos]? == 41
  end

  private def normalize_call(name : String) : String
    name.gsub(/\s+/, "")
  end

  private def skip_callee?(name : String) : Bool
    return true if name.empty?
    return false if name.includes?("->") || name.includes?("::")

    RESERVED.includes?(name.downcase)
  end
end
