require "./cpp_callee_extractor"

# Byte-based call spans and logical statements. Reuse the callee lexer so
# raw strings, character literals and comments cannot change nesting.
module Noir::CppCallParser
  extend self

  record Call, arguments : Array(String), finish : Int32
  record Statement, text : String, row : Int32 do
    # Keep quoted argument values, but require the match to start in code.
    def code_match(pattern : Regex) : Regex::MatchData?
      CppCalleeExtractor.each_code_match(text, pattern) { |match| return match }
      nil
    end
  end

  def parse(source : String, open : Int32, limit : Int32 = source.bytesize) : Call?
    finish = CppCalleeExtractor.find_matching_delimiter(source, open, '(', ')', limit) || return
    Call.new(arguments(source.byte_slice(open + 1, finish - open - 1)), finish)
  end

  def arguments(raw : String) : Array(String)
    parts = [] of String
    start = depth = 0
    CppCalleeExtractor.each_code_match(raw, /[()[\]{},]/) do |match|
      i = match.byte_begin(0)
      case raw.byte_at(i)
      when '('.ord, '['.ord, '{'.ord
        depth += 1
      when ','.ord
        next unless depth.zero?
        parts << raw.byte_slice(start, i - start).strip
        start = i + 1
      else
        depth -= 1 if depth > 0
      end
    end
    last = raw.byte_slice(start..).strip
    parts << last unless last.empty?
    parts
  end

  # Keep multiple statements on the same row distinct. Braces on their own
  # introduce scopes, so only parentheses and subscripts suppress a break.
  def statements(source : String) : Array(Statement)
    code = CppCalleeExtractor.strip_comments(source)
    lines = CppCalleeExtractor::LineIndex.new(code)
    result = [] of Statement
    start = depth = 0
    CppCalleeExtractor.each_code_match(code, /[()[\];\n]/) do |match|
      i = match.byte_begin(0)
      case code.byte_at(i)
      when '('.ord, '['.ord
        depth += 1
      when ')'.ord, ']'.ord
        depth -= 1 if depth > 0
      else
        next if depth > 0
        text = code.byte_slice(start, i + 1 - start).strip
        result << Statement.new(text, lines.line_number(start)) unless text.empty?
        start = i + 1
      end
    end
    tail = code.byte_slice(start..).strip
    result << Statement.new(tail, lines.line_number(start)) unless tail.empty?
    result
  end
end
