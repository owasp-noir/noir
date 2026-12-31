require "./crystal_lexer"
require "../models/endpoint"
require "./callee_extractor_base"

module Noir::CrystalCalleeExtractor
  extend self
  include Noir::CalleeExtractorBase
  include Noir::CrystalLexer

  RESERVED = Set{
    "abstract", "alias", "annotation", "as", "asm", "begin",
    "break", "case", "class", "def", "do", "else", "elsif",
    "end", "ensure", "enum", "extend", "false", "for", "fun",
    "if", "in", "include", "lib", "macro", "module", "next",
    "nil", "of", "out", "private", "protected", "require",
    "rescue", "return", "self", "struct", "super", "then",
    "true", "type", "union", "unless", "until", "when", "while",
    "with", "yield",
  }

  RECEIVER_CALL_REGEX = /((?:@{1,2})?[A-Za-z_]\w*(?:::[A-Za-z_]\w*)*(?:\.[A-Za-z_]\w*[!?=]?)+)\s*(?:\(|\b|$)/
  BARE_CALL_REGEX     = /(?<![.\w:])([a-z_]\w*[!?=]?)(?:\s*\(|(?=\s+(?:[:'"]|@{1,2}[A-Za-z_]|[A-Za-z_]\w*[!?=]?)))/

  def callees_for_body(body : String, file_path : String, start_line : Int32) : Array(Entry)
    entries = [] of Entry

    CrystalLexer.each_statement_line(body) do |line, row|
      scan_line(strip_comment(line), file_path, start_line + row - 1, entries)
    end

    entries.uniq!
  end

  private def scan_line(line : String, file_path : String, line_number : Int32, entries : Array(Entry))
    line.scan(RECEIVER_CALL_REGEX) do |match|
      next unless code_position?(line, match.byte_begin(0))

      name = match[1]
      next if skip_callee?(name)

      entries << {name, file_path, line_number}
    end

    line.scan(BARE_CALL_REGEX) do |match|
      next unless code_position?(line, match.byte_begin(0))

      name = match[1]
      next if skip_callee?(name)

      entries << {name, file_path, line_number}
    end
  end

  private def skip_callee?(name : String) : Bool
    return true if name.empty?

    last = name.split('.').last
    RESERVED.includes?(last)
  end
end
