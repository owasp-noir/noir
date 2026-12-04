require "./csharp_decl_parser"

module Noir
  # A handler body starts at its first statement (or opening brace). Its
  # registration and declaration can be in different files.
  record CSharpHandlerDeclaration, parameters : String, body : String, body_line : Int32, line : Int32

  class CSharpHandlerDeclarations
    getter unit : CSharpDecl::Unit
    @starts = [0]

    # A simple or dotted receiver, then a type with at most one nested
    # generic argument list. Request DTOs can include a collection wrapper.
    READ_JSON_BODY_RE = /(?<![\w@.])(@?[A-Za-z_]\w*(?:\s*\.\s*@?[A-Za-z_]\w*)*)\s*\.\s*ReadFromJsonAsync\s*<([^<>(),{};]+(?:<[^<>(),{};]+>[^<>(),{};]*)?)>\s*\(/

    def self.json_body_types(body : String, parameter_list : String, implicit_context : Bool = false) : Array(String)
      return [] of String unless body.includes?("ReadFromJsonAsync")

      parameters = CSharpDeclParser.new(CSharpLexer.new(parameter_list)).parse_parameter_list
      receivers = Set(String).new
      parameters.each do |param|
        case param.type.lchop("global::").rchop('?')
        when "HttpRequest", "Microsoft.AspNetCore.Http.HttpRequest"
          receivers << param.name
        when "HttpContext", "Microsoft.AspNetCore.Http.HttpContext"
          receivers << "#{param.name}.Request"
        when ""
          # An untyped single lambda argument uses RequestDelegate.
          receivers << "#{param.name}.Request" if implicit_context && parameters.size == 1
        end
      end
      return [] of String if receivers.empty?

      lexer = CSharpLexer.new(body)
      lexer.masked_source.scan(READ_JSON_BODY_RE).compact_map do |match|
        # A member after another expression (`GetReader(). req`) is not the
        # handler parameter even when its name is the same.
        before = match.begin - 1
        while before >= 0 && lexer.masked[before].whitespace?
          before -= 1
        end
        next if before >= 0 && lexer.masked[before] == '.'

        receiver = match[1].gsub(/[\s@]/, "")
        match[2].gsub(/\s+|\bglobal::/, "") if receivers.includes?(receiver)
      end.uniq!
    end

    def initialize(@lexer : CSharpLexer)
      @unit = CSharpDeclParser.parse(@lexer)
      @lexer.masked.each_with_index { |char, index| @starts << index + 1 if char == '\n' }
    end

    def method(member : CSharpDecl::Member) : CSharpHandlerDeclaration?
      start = member.body_open || member.arrow.try(&.+(2)) || return
      CSharpHandlerDeclaration.new(member.params.join(", ", &.text),
        @lexer.code_source[start...member.finish], line_of(start), member.line + 1)
    end

    # Local functions aren't type members. A declaration is visible only
    # inside its enclosing block, including statements before it.
    def local(name : String, call_line : Int32) : CSharpHandlerDeclaration?
      call = @starts[call_line]? || return
      found = nil
      nearest = -2
      masked = @lexer.masked_source
      masked.scan(/\b#{Regex.escape(name)}\s*\(/) do |match|
        open = match.end - 1
        close = @lexer.matching_delimiter(open) || next
        start = close + 1
        chars = @lexer.masked
        while chars[start]?.try(&.whitespace?)
          start += 1
        end
        next unless chars[start]? == '{' || (chars[start]? == '=' && chars[start + 1]? == '>')
        decl_line = line_of(open)
        next if @unit.member_at(decl_line - 1).try { |member| member.name == name }
        parent = enclosing_brace(match.begin)
        next if parent < nearest
        next if parent >= 0 && !(parent..(@lexer.matching_delimiter(parent) || chars.size)).includes?(call)
        finish = if chars[start] == '{'
                   (@lexer.matching_delimiter(start) || next) + 1
                 else
                   start += 2
                   @lexer.statement_end(start)
                 end
        nearest = parent
        found = CSharpHandlerDeclaration.new(@lexer.code_source[open + 1...close], @lexer.code_source[start...finish], line_of(start), decl_line)
      end
      found
    end

    private def enclosing_brace(offset : Int32) : Int32
      depth = 0
      (offset - 1).downto(0) do |index|
        case @lexer.masked[index]
        when '}' then depth += 1
        when '{'
          return index if depth == 0
          depth -= 1
        end
      end
      -1
    end

    private def line_of(offset)
      @starts.bsearch_index { |start| start > offset } || @starts.size
    end
  end
end
