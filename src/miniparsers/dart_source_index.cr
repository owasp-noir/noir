require "./dart_comments"
require "../utils/char_offsets"

module Noir
  # Character offsets are shared between the original, comment-free and
  # literal-masked views even when a comment contains multibyte text.
  class DartSourceIndex
    record Call, name : String, start : Int32, open : Int32, close : Int32,
      receiver : String?, target : Int32?, assigned : String?, cascade : Bool,
      qualified : Bool, annotated : Bool, scope : Int32?

    record Statement, text : String, code : String, start : Int32, line : Int32,
      depth : Int32, opens : Bool

    getter source : String
    getter code : String
    getter offsets : CharOffsets
    getter calls = [] of Call
    getter pairs = {} of Int32 => Int32

    @mask : CharOffsets
    @scopes = {} of Int32 => Int32
    @by_close = {} of Int32 => Call

    def initialize(content : String)
      @source = DartComments.strip(content)
      @offsets = CharOffsets.new(@source)
      @code = DartComments.strip(@source, mask_literals: true)
      @mask = CharOffsets.new(@code)
      delimiters
      read_calls
    end

    private def delimiters
      stack = [] of Int32
      chars = @mask.chars
      chars.each_with_index do |ch, i|
        case ch
        when '(', '[', '{'
          @scopes[i] = stack.last unless stack.empty?
          stack << i
        when ')', ']', '}'
          next if stack.empty?
          left = stack.pop
          @pairs[left] = i if { {'(', ')'}, {'[', ']'}, {'{', '}'} }.includes?({chars[left], ch})
        end
      end
    end

    private def previous(i)
      chars = @mask.chars
      while i >= 0 && chars[i].whitespace?
        i -= 1
      end
      i
    end

    private def word_before(pos)
      chars = @mask.chars
      last = previous(pos - 1)
      i = last
      while i >= 0 && (chars[i].alphanumeric? || chars[i].in?('_', '$'))
        i -= 1
      end
      {@mask.slice(i + 1, last + 1), i + 1}
    end

    private def assignment(pos)
      equals = previous(pos - 1)
      return unless equals >= 0 && @mask.chars[equals] == '='
      name = word_before(equals)[0]
      name unless name.empty?
    end

    private def read_calls
      chars = @mask.chars
      @code.scan(/(?<![\w$])([a-zA-Z_$][\w$]*)\s*(?:<[\w\s.,?<>]+>\s*)?\(/) do |match|
        open = @mask.end(match) - 1
        close = @pairs[open]?
        next unless close
        start = @mask.begin(match)
        before = previous(start - 1)
        receiver = target = nil
        qualified = cascade = false
        first = start
        if before >= 0 && chars[before] == '.'
          cascade = before > 0 && chars[before - 1] == '.'
          dot = cascade ? before - 1 : before
          dot -= 1 if dot > 0 && chars[dot - 1] == '?'
          if parent = @by_close[previous(dot - 1)]?
            if cascade && parent.cascade
              receiver, target = parent.receiver, parent.target
              qualified = parent.qualified
            else
              target = parent.open
            end
          else
            receiver, first = word_before(dot)
            prefix = previous(first - 1)
            qualified = prefix >= 0 && chars[prefix] == '.' && word_before(prefix)[0] != "this"
          end
        end
        prefix = previous(first - 1)
        annotated = prefix >= 0 && chars[prefix] == '@'
        assigned = target ? nil : assignment(first)
        call = Call.new(match[1], start, open, close, receiver, target, assigned, cascade, qualified, annotated, @scopes[open]?)
        @calls << call
        @by_close[close] = call
      end
    end

    # Jump across nested arguments using the same pairs that bound each call.
    # A generic type list can also contain commas (Map<String, int>).
    def argument_starts(call : Call) : Array(Int32)
      starts = [call.open + 1]
      i = starts.first
      chars = @mask.chars
      while i < call.close
        if finish = @pairs[i]?
          i = finish
        elsif chars[i] == '<' && (generic = @mask.match(/\G<[\w\s.,?<>]+>/, i))
          i = @mask.end(generic) - 1
        elsif chars[i] == ','
          starts << i + 1
        end
        i += 1
      end
      starts
    end

    def arguments(call : Call) : Array(String)
      starts = argument_starts(call)
      args = starts.map_with_index do |start, i|
        @offsets.slice(start, (starts[i + 1]? || call.close + 1) - 1).strip
      end
      args.pop if args.last?.try(&.empty?)
      args
    end

    def named_arguments(call : Call) : Hash(String, String)
      result = {} of String => String
      arguments(call).each do |arg|
        if match = arg.match(/\A([a-zA-Z_$][\w$]*)\s*:\s*/)
          result[match[1]] = arg.byte_slice(match.byte_end(0)..)
        end
      end
      result
    end

    def declaration?(call : Call) : Bool
      !call.receiver && !call.target && !!@mask.match(/\G\s*(?:async\*?|sync\*)?\s*(?:\{|=>)/, call.close + 1)
    end

    # Fold guarded statements across lines and isolate siblings on one line.
    def statements : Array(Statement)
      result = [] of Statement
      depth = 0
      start = 0
      i = 0
      chars = @mask.chars
      while i < chars.size
        ch = chars[i]
        if ch.in?('{', '}', ';') || i == chars.size - 1 || (ch == ':' && @mask.slice(start, i).lstrip.starts_with?("case "))
          while start <= i && chars[start].whitespace?
            start += 1
          end
          if start <= i && ch != '}'
            result << Statement.new(@offsets.slice(start, i + 1).tr("\r\n", "  "), @mask.slice(start, i + 1).tr("\r\n", "  "), start, @offsets.line(start), depth, ch == '{')
          end
          depth += 1 if ch == '{'
          depth -= 1 if ch == '}' && depth > 0
          start = i + 1
        end
        i += 1
      end
      result
    end
  end
end
