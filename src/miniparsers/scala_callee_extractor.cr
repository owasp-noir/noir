require "../models/endpoint"
require "./callee_extractor_base"
require "../minilexers/scala_lexer"

module Noir::ScalaCalleeExtractor
  extend self
  include Noir::CalleeExtractorBase

  RESERVED = Set{
    "abstract", "case", "catch", "class", "def", "do", "else",
    "extends", "false", "final", "finally", "for", "forSome",
    "if", "implicit", "import", "lazy", "match", "new", "null",
    "object", "override", "package", "private", "protected",
    "return", "sealed", "super", "this", "throw", "trait", "try",
    "true", "type", "val", "var", "while", "with", "yield",
    "println", "Some", "None", "Nil",
  }

  RECEIVER_CALL_REGEX = /([A-Za-z_]\w*(?:\s*\.\s*[A-Za-z_]\w*)+)\s*(?:\(|\{)/
  BARE_CALL_REGEX     = /(?<![.\w])([A-Za-z_]\w*)\s*(?:\(|\{)/

  def callees_for_body(body : String, file_path : String, start_line : Int32) : Array(Entry)
    return [] of Entry unless body.includes?('(') || body.includes?('{')
    entries = [] of Tuple(Int32, Entry)
    code = Noir::ScalaLexer.new(body).masked.join
    # Keep PCRE offsets in bytes throughout, including after non-ASCII text.
    line_offsets = [0]
    while newline = code.byte_index('\n'.ord.to_u8, line_offsets.last)
      line_offsets << newline + 1
    end

    scan_code(code, file_path, start_line, line_offsets, entries)
    entries.sort_by!(&.[0]).map(&.[1]).uniq!
  end

  def strip_non_code_with_state(line : String,
                                block_comment_depth : Int32,
                                in_multiline_string : Bool,
                                preserve_strings : Bool = false) : Tuple(String, Int32, Bool)
    lexer = Noir::ScalaLexer.new(line)
    result = preserve_strings ? (lexer.code_lines.first? || "") : (lexer.masked_lines.first? || "")
    {result, 0, false}
  end

  private def scan_code(code : String,
                        file_path : String,
                        start_line : Int32,
                        line_offsets : Array(Int32),
                        entries : Array(Tuple(Int32, Entry)))
    code.scan(RECEIVER_CALL_REGEX) do |match|
      name = normalized_name(match[1])
      next if skip_callee?(name)

      offset = call_offset(match)
      entries << {offset, {name, file_path, line_for_offset(offset, start_line, line_offsets)}}
    end

    code.scan(BARE_CALL_REGEX) do |match|
      name = match[1]
      name_start = match.byte_begin(1)
      next if dotted_receiver_continuation?(code, name_start)
      next if skip_callee?(name)

      offset = call_offset(match)
      entries << {offset, {name, file_path, line_for_offset(offset, start_line, line_offsets)}}
    end
  end

  private def call_offset(match : Regex::MatchData) : Int32
    match.byte_end(0) - 1
  end

  private def line_for_offset(offset : Int32, start_line : Int32, line_offsets : Array(Int32)) : Int32
    after = line_offsets.bsearch_index { |line| line > offset } || line_offsets.size
    start_line + after - 1
  end

  private def dotted_receiver_continuation?(code : String, name_start : Int32) : Bool
    index = name_start - 1
    while index >= 0 && code.byte_at(index).unsafe_chr.ascii_whitespace?
      index -= 1
    end
    index >= 0 && code.byte_at(index) == '.'.ord
  end

  private def normalized_name(name : String) : String
    name.gsub(/\s+/, "")
  end

  private def skip_callee?(name : String) : Bool
    return true if name.empty?

    last = name.split('.').last
    RESERVED.includes?(last)
  end
end
