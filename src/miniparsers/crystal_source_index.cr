require "../utils/call_fold"
require "./crystal_lexer"

module Noir
  # Statements are numbered independently of source lines. A wrapped
  # invocation occupies one slot, and siblings separated by ';' each have
  # their own. Preserve physical positions for diagnostics and callee bodies.
  class CrystalSourceIndex
    getter lines = [] of String
    getter rows = [] of Int32
    getter depths = [] of Int32
    getter ends = {} of Int32 => Int32
    @stack = [] of Int32
    @blocks = Set(Int32).new

    OPEN                = /(?:\A|=\s*|\breturn\s+|\(\s*)(?:(?:private|protected|abstract)\s+)?(?:def|class|struct|module|enum|macro|lib|annotation|case|select|begin|if|unless|while|until|for)\b(?![!?:])/
    BRANCH              = /\A(?:when|in|else|elsif|rescue|ensure)\b(?![!?:])/
    DO                  = /(?<![\w.:@])do\b(?![!?:])(?:\s*\|[^|]*\|)?/
    END_TOKEN           = /(?<![\w.:@])end\b(?![!?:])/
    MAX_STATEMENT_LINES = 256

    CALL               = /(?<![.@\w:])([a-z_]\w*[!?]?)\s*(?:\(\s*)?(?:"((?:[^"\\]++|\\.)*)"|'((?:[^'\\]++|\\.)*)')(?=\s*(?:[,;){}]|do\b|$))/
    RECEIVER_CALL      = /(?<![.\w@:$])(@{0,2}[A-Za-z_]\w*(?:::[A-Za-z_]\w*)*)\.([a-z_]\w*[!?]?)\s*(?:\(\s*)?(?:"((?:[^"\\]++|\\.)*)"|'((?:[^'\\]++|\\.)*)')(?=\s*(?:[,;){}]|do\b|$))/
    LITERAL_ASSIGNMENT = /\A\s*([A-Z][A-Z0-9_]*)\s*=\s*(?:"((?:[^"\\]++|\\.)*)"|'((?:[^'\\]++|\\.)*)')\s*\z/

    def initialize(source : String)
      pending = [] of String
      first = depth = 0
      CrystalLexer.each_statement_line(source) do |raw_line, row|
        line = raw_line.strip
        next if line.empty? || line.starts_with?('#')
        start = 0
        finish = line.bytesize
        CrystalLexer.walk_code(line, line.bytesize) do |i, byte|
          case byte
          when '#'.ord
            finish = i
            break
          when '('.ord, '['.ord, '{'.ord
            depth += 1
          when ')'.ord, ']'.ord, '}'.ord
            depth -= 1 if depth > 0
          when ';'.ord
            next unless depth == 0
            pending << line.byte_slice(start, i - start).strip
            statement(joined(pending), first == 0 ? row : first)
            pending.clear
            first = 0
            start = i + 1
          end
        end
        tail = start == 0 && finish == line.bytesize ? line : line.byte_slice(start, finish - start).strip
        next if tail.empty?
        first = row if first == 0
        pending << tail
        # A case used as a call argument has its own statement block.
        depth = 0 if depth > 0 && tail.includes?("case") && code_match(tail, /\(\s*case\b(?![!?:])/)
        if pending.size < MAX_STATEMENT_LINES
          next if depth > 0 || tail.ends_with?(',') || tail.ends_with?("&&") || tail.ends_with?("||")
        end
        depth = 0
        statement(joined(pending), first)
        pending.clear
        first = 0
      end
      statement(joined(pending), first) unless pending.empty?
    end

    def open_count : Int32
      @stack.size
    end

    def self.literal_call(text : String, names : Array(String)) : Tuple(String, String)?
      return unless text.includes?('"') || text.includes?('\'')
      cursor = nil.as(CrystalLexer::CodeCursor?)
      inspected = false
      text.scan(CALL) do |match|
        offset = match.byte_begin(1)
        executable = if inspected
                       (cursor ||= CrystalLexer::CodeCursor.new(text)).code?(offset)
                     else
                       inspected = true
                       CrystalLexer.code_position?(text, offset)
                     end
        next unless executable
        verb = match[1]
        next unless names.includes?(verb)
        literal = match[2]? || match[3]
        literal = literal.gsub(/\\(["'\\])/, "\\1") if literal.includes?('\\')
        return {verb, literal}
      end
      nil
    end

    def self.literal_assignment(text : String) : Tuple(String, String)?
      return unless match = text.match(LITERAL_ASSIGNMENT)
      literal = match[2]? || match[3]
      return if literal.includes?("\#{")
      literal = literal.gsub(/\\(["'\\])/, "\\1") if literal.includes?('\\')
      {match[1], literal}
    end

    def self.receiver_literal_call(text : String, names : Array(String), receivers : Set(String)) : Tuple(String, String, String)?
      return if receivers.empty? || (!text.includes?('"') && !text.includes?('\''))
      cursor = nil.as(CrystalLexer::CodeCursor?)
      inspected = false
      text.scan(RECEIVER_CALL) do |match|
        offset = match.byte_begin(1)
        executable = if inspected
                       (cursor ||= CrystalLexer::CodeCursor.new(text)).code?(offset)
                     else
                       inspected = true
                       CrystalLexer.code_position?(text, offset)
                     end
        next unless executable
        receiver = match[1]
        next unless receivers.includes?(receiver)
        verb = match[2]
        next unless names.includes?(verb)
        literal = match[3]? || match[4]
        literal = literal.gsub(/\\(["'\\])/, "\\1") if literal.includes?('\\')
        return {receiver, verb, literal}
      end
      nil
    end

    # Fold before discarding physical boundaries, so a formatter's trailing
    # comma on a wrapped subscript does not become part of the key.
    private def joined(parts : Array(String)) : String
      return parts.first if parts.size == 1
      text = CallFold.fold(parts, keep_continuations: false, drop_commas: false) { |line| line }.reject(&.empty?).join(' ')
      return text unless text.includes?(',')
      commas = [] of Int32
      CrystalLexer.walk_code(text, text.bytesize) do |offset, byte|
        next unless byte == ','.ord
        following = offset + 1
        while (char = text.byte_at?(following)) && char.unsafe_chr.ascii_whitespace?
          following += 1
        end
        commas << offset if text.byte_at?(following).in?(')'.ord, ']'.ord)
      end
      return text if commas.empty?
      String.build do |io|
        start = 0
        commas.each do |offset|
          io << text.byte_slice(start, offset - start)
          start = offset + 1
        end
        io << text.byte_slice(start)
      end
    end

    # Stop at the first executable match. A quoted example can precede
    # a real block on the same line.
    private def code_match(text : String, pattern : Regex, start = 0) : Regex::MatchData?
      text.scan(pattern) do |match|
        offset = match.byte_begin(0)
        next if offset < start
        return match if offset == 0 || CrystalLexer.code_position?(text, offset)
      end
      nil
    end

    private def statement(raw : String, row : Int32)
      text = raw.strip
      return if text.empty?
      if text.starts_with?("end") && text.matches?(/\Aend\b(?![!?:])/)
        @stack.pop?.try { |opener| @ends[opener] = @lines.size }
        if text.bytesize > 3 && (remainder = text.byte_slice(3).lstrip).starts_with?("end") && remainder.matches?(/\Aend\b(?![!?:])/)
          append("end", row, @stack.size)
          statement(remainder, row)
        else
          append(text, row, @stack.size)
        end
        return
      end

      block = code_match(text, DO) if text.includes?("do")
      unless block || (text.starts_with?("abstract") && text.matches?(/\Aabstract\s+def\b/))
        opener = code_match(text, OPEN)
      end
      if (opening = block || opener) && text.includes?("end")
        # A folded expression can contain an earlier, unrelated `end`.
        start = opening.byte_end(0)
        closer = code_match(text, END_TOKEN, start)
      end
      depth = @stack.size
      depth -= 1 if depth > 0 && BRANCH.matches?(text)
      if block
        append(text.byte_slice(0, block.byte_end(0)), row, depth)
        @blocks << @lines.size - 1
        @stack << @lines.size - 1
        stop = closer.try(&.byte_begin(0)) || text.bytesize
        tail = text.byte_slice(block.byte_end(0), stop - block.byte_end(0)).strip
        statement(tail, row) unless tail.empty?
        if closer
          @ends[@stack.pop] = @lines.size
          append("end", row, @stack.size)
          remainder = text.byte_slice(closer.byte_end(0)).strip
          statement(remainder, row) unless remainder.empty?
        end
      else
        append(text, row, depth)
        @stack << @lines.size - 1 if opener && !closer
      end
    end

    private def append(text, row, depth)
      @lines << (depth == 0 ? text : "  " * depth + text)
      @rows << row
      @depths << depth
    end

    # Reconstruct only this block, retaining gaps and sharing a physical
    # row between inline statements. Callee offsets stay relative to it.
    def body(index : Int32, require_do : Bool = false) : Tuple(String, Int32)?
      return if require_do && !@blocks.includes?(index)
      finish = @ends[index]? || return
      start = @rows[index + 1]? || @rows[index]
      row = start
      text = String.build do |io|
        (index + 1...finish).each do |i|
          io << "; " if i > index + 1 && @rows[i] == row
          io << "\n" * (@rows[i] - row)
          io << @lines[i]
          row = @rows[i]
        end
      end
      {text, start}
    end
  end
end
