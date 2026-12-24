require "./haskell_callee_extractor"
require "../utils/char_offsets"

module Noir
  # Layout positions refer to physical lines in the comment-stripped source.
  # A dedent closes all deeper blocks, while blank lines leave them open.
  class HaskellSourceIndex
    getter lines : Array(String)
    getter code : String
    private getter code_lines : Array(String) { @code.lines }
    getter text : String
    getter ends : Array(Int32)
    @quotes = [] of Tuple(Int32, Int32)
    @offsets : CharOffsets

    def initialize(@text : String)
      @code = HaskellCalleeExtractor.strip_non_code(@text, @quotes)
      @offsets = CharOffsets.new(@text)
      # Keep the original spans for Yesod, but exclude quasiquoted data
      # from ordinary declarations, applications and layout boundaries.
      unless @quotes.empty?
        chars = @offsets.chars.dup
        @quotes.each do |start, finish|
          next unless finish >= 2 && chars[finish - 2] == '|' && chars[finish - 1] == ']'
          (start...finish).each { |i| chars[i] = ' ' unless chars[i] == '\n' }
        end
        @text = chars.join
      end
      @lines = @text.lines
      @ends = Array(Int32).new(@lines.size, @lines.size)
      stack = [] of Tuple(Int32, Int32)
      @lines.each_with_index do |line, i|
        next if line.blank?
        indent = 0
        line.each_char do |ch|
          case ch
          when ' '  then indent += 1
          when '\t' then indent += 8 - indent % 8
          else           break
          end
        end
        while !stack.empty? && stack.last[1] >= indent
          @ends[stack.pop[0]] = i
        end
        stack << {i, indent}
      end
    end

    # Only fold the head of an application through its first literal.
    # The body stays on its own lines for callee attribution.
    def literal_head(start : Int32) : Tuple(String, Int32)
      line = @lines[start]
      return {line, start} if line.includes?('"')
      last = start
      while last + 1 < @ends[start]
        last += 1
        if @lines[last].includes?('"')
          return {@lines[start..last].join(" "), last}
        end
      end
      {line, start}
    end

    def each_application(&)
      i = 0
      while i < @lines.size
        line = @lines[i]
        row = i + 1
        if !line.blank? && !line.includes?('"')
          j = i + 1
          while j < @ends[i] && @lines[j].blank?
            j += 1
          end
          if j < @ends[i] && @lines[j].lstrip.starts_with?('"')
            line = line + " " + @lines[j].strip
            i = j
          end
        end
        yield line, row
        i += 1
      end
    end

    def each_quasiquote(&)
      @quotes.each do |start, finish|
        literal = @offsets.slice(start, finish)
        next unless literal.ends_with?("|]")
        name, _, body = literal[1...-2].partition('|')
        yield name, body, @offsets.line(start)
      end
    end

    # Find a declaration's record without counting braces in a type-level
    # string or stopping at an intervening comment.
    def record_body(start : Int32) : Tuple(String, Int32)?
      open = nil
      depth = 0
      (start...@ends[start]).each do |row|
        code_lines[row].each_char_with_index do |ch, col|
          case ch
          when '{'
            open ||= {row, col}
            depth += 1
          when '}'
            next unless left = open
            depth -= 1
            next unless depth.zero?
            first, offset = left
            block = @lines[first..row]
            block[-1] = block.last[0...col]
            block[0] = block.first[(offset + 1)..]
            return {block.join('\n'), row + 1}
          end
        end
      end
      nil
    end
  end
end
