require "./csharp_decl_parser"

module Noir
  module CSharpDecl
    # Character offsets and zero-based rows use the same coordinate system
    # as CSharpLexer. The closing parenthesis is inclusive.
    record Call, name : String, receiver : String?, args : Array(Arg), start : Int32,
      open : Int32, close : Int32, row : Int32, end_row : Int32, type_args : String?,
      member_access : Bool, constructor : Bool do
      def argument(name : String, index : Int32 = 0) : Arg?
        args.find { |arg| arg.name == name } || args[index]?.try { |arg| arg if arg.positional? }
      end

      def literal(index : Int32 = 0) : String?
        args[index]?.try(&.literal)
      end
    end
  end

  class CSharpDeclParser
    # Reuse the declaration lexer's literal, preprocessor and delimiter
    # handling for invocations inside method bodies and top-level statements.
    def self.calls(source : String, names : Array(String)) : Array(CSharpDecl::Call)
      new(CSharpLexer.new(source)).calls(names)
    end

    def calls(names : Array(String), from : Int32 = 0, stop : Int32 = @size) : Array(CSharpDecl::Call)
      result = [] of CSharpDecl::Call
      i = from
      while i < stop
        unless word = read_ident(i, stop)
          i += 1
          next
        end
        start = i
        name, i = word
        next unless names.includes?(name)
        open = skip_ws(i, stop)
        type_args = nil
        if @m[open]? == '<'
          angle = matching_angle(open, stop) || next
          type_args = text(open + 1, angle).strip
          open = skip_ws(angle + 1, stop)
        end
        next unless @m[open]? == '('
        close = matching(open, stop) || next
        args = parse_args(open + 1, close, angles: true)
        before = start - 1
        while before >= 0 && @m[before].whitespace?
          before -= 1
        end
        member_access = before >= 0 && @m[before] == '.'
        constructor = before >= 2 && masked_text(before - 2, before + 1) == "new" &&
                      (before == 2 || !ident_char?(@m[before - 3]))
        result << CSharpDecl::Call.new(name, member_access ? call_receiver(before) : nil, args, start, open, close,
          line_of(start), line_of(close), type_args, member_access, constructor)
      end
      result
    end

    private def call_receiver(dot : Int32) : String?
      i = dot - 1
      i -= 1 if i >= 0 && @m[i] == '?'
      while i >= 0 && @m[i].whitespace?
        i -= 1
      end
      finish = i + 1
      while i >= 0 && ident_char?(@m[i])
        i -= 1
      end
      masked_text(i + 1, finish) if finish > i + 1
    end

    # Attributes can decorate lambda arguments as well as declared members.
    # Keep their offsets so callers can merge them with invocation sites.
    def each_attribute(names : Array(String), &)
      i = 0
      while i < @size
        if @m[i] == '[' && (close = matching(i, @size))
          parse_attribute_list(i, close).each do |attr|
            next unless names.includes?(attr.name)
            head = masked_text(close + 1, Math.min(@size, close + 256))
            member = head.match(/\A\s*(?:(?:public|private|protected|required|static|readonly|internal)\s+)*[\w.<>?,\[\]]+\s+@?(\w+)/).try(&.[1])
            yield i, attr, member
          end
          i = close
        end
        i += 1
      end
    end

    def assigned_name(call : CSharpDecl::Call) : String?
      prefix = masked_text(Math.max(call.start - 200, 0), call.start)
      prefix.match(/(\w+)\s*=\s*(?:new\s+)?\z/).try(&.[1])
    end

    # First lambda at the requested expression level. Arrows inside strings
    # and inside nested calls do not delimit the handler parameter list.
    def lambda_parameters : String?
      opens = [] of Int32
      last_open = nil
      @m.each_with_index do |char, i|
        case char
        when '(', '[', '{' then opens << i
        when ')', ']', '}' then last_open = opens.pop?
        when '='
          next unless @m[i + 1]? == '>' && opens.empty?
          finish = i
          while finish > 0 && @m[finish - 1].whitespace?
            finish -= 1
          end
          return if finish == 0
          if @m[finish - 1] == ')' && last_open
            return text(last_open + 1, finish - 1)
          end
          start = finish
          while start > 0 && ident_char?(@m[start - 1])
            start -= 1
          end
          return text(start, finish)
        end
      end
    end
  end
end
