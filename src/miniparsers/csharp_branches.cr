require "./csharp_calls"

module Noir
  # Aligned rows for consumers that retain source locations. An if/switch
  # condition can span rows and a case ends at the next sibling label or
  # the end of its enclosing switch, independently of indentation.
  class CSharpBranches
    getter code : Array(String)
    getter masked : Array(String)
    getter depths = [] of Int32
    @ends = {} of Int32 => Int32

    def initialize(lexer : CSharpLexer)
      @code = lexer.code_lines.dup
      @masked = lexer.masked_lines.dup
      CSharpDeclParser.new(lexer).calls(%w[if switch]).each do |guard|
        row = guard.row
        if guard.end_row > row && guard.end_row < @code.size
          [@code, @masked].each do |lines|
            lines[row] = lines[row..guard.end_row].join(" ")
            (row + 1..guard.end_row).each { |n| lines[n] = "" }
          end
        end
        i = guard.close + 1
        while lexer.masked[i]?.try(&.whitespace?)
          i += 1
        end
        finish = lexer.matching_delimiter(i) if lexer.masked[i]? == '{'
        finish ||= lexer.statement_end(i)
        @ends[row] = guard.end_row + lexer.masked[guard.close...finish].count('\n')
      end

      depth = 0
      cases = {} of Int32 => Int32
      @masked.each_with_index do |line, row|
        @depths << depth
        if line.lstrip.starts_with?("case ") || line.lstrip.starts_with?("default:")
          cases[depth]?.try { |previous| @ends[previous] = row - 1 }
          cases[depth] = row
        end
        line.each_char do |char|
          case char
          when '{' then depth += 1
          when '}'
            cases.delete(depth).try { |previous| @ends[previous] = row - 1 }
            depth -= 1
          end
        end
      end
      @depths << depth
    end

    def block(row : Int32) : String
      finish = @ends[row]? || row
      @code[row..Math.max(row, finish)].join('\n')
    end
  end
end
