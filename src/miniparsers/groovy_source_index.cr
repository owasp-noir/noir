require "../utils/groovy_literal_scanner"
require "../utils/char_offsets"

module Noir
  # Character spans into aligned source and code views. Each statement has
  # at most one trailing closure. Its children retain their original bounds.
  class GroovySourceIndex
    record Statement, text : String, code : String, start : Int32, row : Int32,
      scope : Int32?, block : Int32? do
      # Keep literal arguments but require the call itself to start in code.
      def code_match(pattern : Regex) : Regex::MatchData?
        each_code_match(pattern) { |match| return match }
        nil
      end

      def each_code_match(pattern : Regex, &) : Nil
        text.scan(pattern) { |match| yield match unless code[match.begin(0)].whitespace? }
      end
    end

    getter source : String
    getter code : String
    getter offsets : CharOffsets
    getter pairs = {} of Int32 => Int32
    getter statements = [] of Statement
    @mask : CharOffsets

    def initialize(input : String)
      chars = input.chars
      masked = chars.dup
      opens = [] of Int32
      i = 0
      while i < chars.size
        comment = false
        if chars[i] == '/' && chars[i + 1]? == '/'
          finish = chars.index('\n', i) || chars.size
          comment = true
        elsif chars[i] == '/' && chars[i + 1]? == '*'
          j = i + 2
          while j < chars.size && !(chars[j] == '*' && chars[j + 1]? == '/')
            j += 1
          end
          finish = Math.min(j + 2, chars.size)
          comment = true
        else
          finish = GroovyLiteralScanner.skip_literal(chars, i)
        end
        if finish
          while i < finish
            if chars[i] != '\n'
              masked[i] = ' '
              chars[i] = ' ' if comment
            end
            i += 1
          end
          next
        end
        case chars[i]
        when '(', '[', '{'
          opens << i
        when ')', ']', '}'
          opens.pop?.try { |open| @pairs[open] = i }
        end
        i += 1
      end
      @source = chars.join
      @code = masked.join
      @offsets = CharOffsets.new(@source)
      @mask = CharOffsets.new(@code)
      read_statements
    end

    def body(open : Int32) : String?
      @pairs[open]?.try { |finish| @offsets.slice(open + 1, finish) }
    end

    # Split only at separators belonging to this list or invocation.
    def arguments(open : Int32) : Array(String)
      finish = @pairs[open]? || return [] of String
      result = [] of String
      start = i = open + 1
      while i < finish
        if nested = @pairs[i]?
          i = nested
        elsif @mask.chars[i] == ','
          result << @offsets.slice(start, i).strip
          start = i + 1
        end
        i += 1
      end
      result << @offsets.slice(start, finish).strip if start < finish
      result
    end

    private def read_statements
      scopes = [] of Int32
      chars = @mask.chars
      i = start = 0
      while i < chars.size
        case chars[i]
        when '(', '['
          i = @pairs[i]? || i
        when '{', '}', ';', '\n'
          if chars[i] == '\n'
            j = i + 1
            while j < chars.size && @offsets.chars[j].whitespace?
              j += 1
            end
            if chars[j]?.try(&.in?('{', '.')) || @offsets.slice(start, i).rstrip.ends_with?(',')
              i += 1
              next
            end
          end
          block = chars[i] == '{' ? i : nil
          add_statement(start, i, scopes.last?, block)
          scopes << i if chars[i] == '{'
          scopes.pop? if chars[i] == '}'
          start = i + 1
        end
        i += 1
      end
      add_statement(start, chars.size, scopes.last?, nil)
    end

    private def add_statement(start, finish, scope, block)
      while start < finish && @offsets.chars[start].whitespace?
        start += 1
      end
      return if start >= finish
      text = @offsets.slice(start, finish)
      mask = @mask.slice(start, finish)
      @statements << Statement.new(text, mask, start, @offsets.line(start), scope, block)
    end
  end
end
