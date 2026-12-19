require "../models/endpoint"
require "./callee_extractor_base"

module Noir::FsharpCalleeExtractor
  extend self
  include Noir::CalleeExtractorBase

  alias StripState = NamedTuple(block_comment_depth: Int32, triple_string: Bool, verbatim_string: Bool, regular_string: Bool)

  INITIAL_STATE = {
    block_comment_depth: 0,
    triple_string:       false,
    verbatim_string:     false,
    regular_string:      false,
  }

  RESERVED = Set{
    "abstract", "and", "as", "assert", "base", "begin", "class", "default",
    "delegate", "do", "done", "downcast", "downto", "elif", "else", "end",
    "exception", "extern", "false", "finally", "for", "fun", "function",
    "global", "if", "in", "inherit", "inline", "interface", "internal",
    "lazy", "let", "let!", "match", "member", "module", "mutable",
    "namespace", "new", "not", "null", "of", "open", "or", "override",
    "private", "public", "rec", "return", "return!", "select", "static",
    "struct", "then", "to", "true", "try", "type", "upcast", "use", "use!",
    "val", "void", "when", "while", "with", "yield", "yield!",
    "GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS",
    "choose", "route", "routeCi", "routef", "routex", "subRoute",
    "subRouteCi", "subRoutef", "task", "async", "next", "ctx", "context",
  }

  QUALIFIED_CALL_REGEX = /(?<![A-Za-z0-9_'])((?:[A-Za-z_][A-Za-z0-9_']*)(?:\s*\.\s*[A-Za-z_][A-Za-z0-9_']+)+)(?:\s*<[^>\n]*>)?\s*(?:\(|(?=\s+(?:[A-Za-z_(@"]|\d)))/
  CHAIN_CALL_REGEX     = />=>\s*([A-Za-z_][A-Za-z0-9_']*(?:\s*\.\s*[A-Za-z_][A-Za-z0-9_']+)*)/
  PIPE_CALL_REGEX      = /\|>\s*([A-Za-z_][A-Za-z0-9_']*(?:\s*\.\s*[A-Za-z_][A-Za-z0-9_']+)*)/
  ASSIGN_CALL_REGEX    = /\b(?:let!?|use!?)\s+[A-Za-z_][A-Za-z0-9_']*(?:\s*:[^=]+)?\s*=\s*([A-Za-z_][A-Za-z0-9_']*(?:\s*\.\s*[A-Za-z_][A-Za-z0-9_']+)*)(?:\s*<[^>\n]*>)?\s*(?:\(|(?=\s+(?:[A-Za-z_(@"]|\d)))/
  RETURN_CALL_REGEX    = /\breturn!?\s+([A-Za-z_][A-Za-z0-9_']*(?:\s*\.\s*[A-Za-z_][A-Za-z0-9_']+)*)(?:\s*<[^>\n]*>)?\s*(?:\(|(?=\s+(?:[A-Za-z_(@"]|\d)))/
  PAREN_CALL_REGEX     = /[(,]\s*([A-Za-z_][A-Za-z0-9_']*)\s+(?=[A-Za-z_(@"])/
  STATEMENT_CALL_REGEX = /^\s*([A-Za-z_][A-Za-z0-9_']*(?:\s*\.\s*[A-Za-z_][A-Za-z0-9_']+)*)\b(?:\s*<[^>\n]*>)?\s*(?:$|(?=[A-Za-z_(@"]))/

  def callees_for_body(body : String, file_path : String, start_line : Int32) : Array(Entry)
    entries = [] of Entry
    state = INITIAL_STATE

    body.each_line.with_index do |line, index|
      stripped, state = strip_non_code_with_state(line, state)
      scan_line(stripped, file_path, start_line + index, entries)
    end

    entries.uniq
  end

  # Masks F# string and character literals while preserving character
  # positions and newlines for route scanners that work with source offsets.
  def mask_strings(chars : Array(Char)) : String
    result = String::Builder.new
    index = 0

    while index < chars.size
      if chars[index] == '\''
        if finish = char_literal_close(chars, index)
          while index <= finish
            result << ' '
            index += 1
          end
        else
          result << chars[index]
          index += 1
        end
      elsif chars[index] == '"'
        finish = skip_string_literal(chars, index)
        while index < finish
          result << (chars[index] == '\n' ? '\n' : ' ')
          index += 1
        end
      else
        result << chars[index]
        index += 1
      end
    end

    result.to_s
  end

  # Returns the index just past the F# string literal at `open_idx`.
  # Supports regular, triple-quoted and verbatim string forms.
  def skip_string_literal(chars : Array(Char), open_idx : Int32) : Int32
    size = chars.size
    verbatim = (open_idx > 0 && chars[open_idx - 1] == '@') ||
               (open_idx > 1 && chars[open_idx - 1] == '$' && chars[open_idx - 2] == '@')
    if !verbatim && open_idx + 2 < size && chars[open_idx + 1] == '"' && chars[open_idx + 2] == '"'
      j = open_idx + 3
      while j + 2 < size
        break if chars[j] == '"' && chars[j + 1] == '"' && chars[j + 2] == '"'
        j += 1
      end
      return j + 2 < size ? j + 3 : size
    end

    j = open_idx + 1
    while j < size
      c = chars[j]
      if verbatim && c == '"' && chars[j + 1]? == '"'
        j += 2
        next
      elsif !verbatim && c == '\\'
        j += 2
        next
      elsif c == '"'
        return j + 1
      end
      j += 1
    end
    size
  end

  private def scan_line(line : String, file_path : String, line_number : Int32, entries : Array(Entry))
    candidates = [] of Tuple(Int32, String)

    scan_candidates(line, QUALIFIED_CALL_REGEX, candidates)
    scan_candidates(line, CHAIN_CALL_REGEX, candidates)
    scan_candidates(line, PIPE_CALL_REGEX, candidates)
    scan_candidates(line, ASSIGN_CALL_REGEX, candidates)
    scan_candidates(line, RETURN_CALL_REGEX, candidates)
    scan_candidates(line, PAREN_CALL_REGEX, candidates)
    scan_candidates(line, STATEMENT_CALL_REGEX, candidates)

    candidates.sort_by! { |position, _| position }
    candidates.each do |_, name|
      next if skip_callee?(name)

      entries << {name, file_path, line_number}
    end
  end

  private def scan_candidates(line : String, regex : Regex, candidates : Array(Tuple(Int32, String)))
    line.scan(regex) do |match|
      candidates << {match.begin(1) || 0, normalize_name(match[1])}
    end
  end

  private def normalize_name(name : String) : String
    name.gsub(/\s+/, "")
  end

  private def skip_callee?(name : String) : Bool
    return true if name.empty?

    last = name.split('.').last
    RESERVED.includes?(last)
  end

  private def strip_non_code_with_state(line : String, state : StripState) : Tuple(String, StripState)
    chars = line.chars
    block_comment_depth = state[:block_comment_depth]
    triple_string = state[:triple_string]
    verbatim_string = state[:verbatim_string]
    regular_string = state[:regular_string]
    index = 0
    stripped = String::Builder.new

    while index < chars.size
      char = chars[index]

      if block_comment_depth > 0
        if char == '(' && chars[index + 1]? == '*'
          block_comment_depth += 1
          index += 1
        elsif char == '*' && chars[index + 1]? == ')'
          block_comment_depth -= 1
          index += 1
        end
      elsif verbatim_string
        if char == '"'
          if chars[index + 1]? == '"'
            index += 1
          else
            verbatim_string = false
          end
        end
      elsif regular_string
        if char == '\\'
          index += 1 if index + 1 < chars.size
        elsif char == '"'
          regular_string = false
        end
      elsif triple_string
        if triple_string_delimiter?(chars, index)
          triple_string = false
          index += 2
        end
      elsif triple_string_delimiter?(chars, index)
        triple_string = true
        index += 2
      elsif char == '\''
        if finish = char_literal_close(chars, index)
          while index <= finish
            stripped << ' '
            index += 1
          end
          index -= 1
        else
          stripped << char
        end
      elsif (char == '$' && chars[index + 1]? == '@' && chars[index + 2]? == '"') ||
            (char == '@' && chars[index + 1]? == '$' && chars[index + 2]? == '"')
        verbatim_string = true
        index += 2
      elsif char == '/' && chars[index + 1]? == '/'
        break
      elsif char == '(' && chars[index + 1]? == '*'
        block_comment_depth += 1
        index += 1
      elsif char == '@' && chars[index + 1]? == '"'
        verbatim_string = true
        index += 1
      elsif char == '"'
        regular_string = true
      else
        stripped << char
      end

      index += 1
    end

    regular_string = false unless regular_string && trailing_backslash_continuation?(chars)

    next_state = {
      block_comment_depth: block_comment_depth,
      triple_string:       triple_string,
      verbatim_string:     verbatim_string,
      regular_string:      regular_string,
    }
    {stripped.to_s, next_state}
  end

  private def triple_string_delimiter?(chars : Array(Char), index : Int32) : Bool
    chars[index]? == '"' && chars[index + 1]? == '"' && chars[index + 2]? == '"'
  end

  def char_literal_close(chars : Array(Char), index : Int32) : Int32?
    if index > 0
      previous = chars[index - 1]
      return if previous.alphanumeric? || previous == '_' || previous == '\'' || previous == '<'
    end
    return if index + 1 >= chars.size

    if chars[index + 1] == '\\'
      cursor = index + 2
      limit = index + 10
      while cursor < chars.size && cursor <= limit
        return cursor if chars[cursor] == '\''
        cursor += 1
      end
      nil
    else
      index + 2 if index + 2 < chars.size && chars[index + 2] == '\''
    end
  end

  private def trailing_backslash_continuation?(chars : Array(Char)) : Bool
    count = 0
    index = chars.size - 1
    while index >= 0 && chars[index].whitespace?
      index -= 1
    end
    while index >= 0 && chars[index] == '\\'
      count += 1
      index -= 1
    end
    count.odd?
  end
end
