require "./csharp_decl_parser"

module Noir
  # Literal and constant request keys in Minimal API and Carter handlers.
  # Match in comment-blanked code so keys retain their quotes, then check
  # the corresponding masked character to exclude snippets inside strings.
  module CSharpRequestReads
    extend self

    STRING    = /(?:"{3,}[^"\r\n]*"{3,}|@"(?:[^"]|"")*"|"(?:[^"\\\n]|\\.)*")/
    CONSTANT  = /\bconst\s+string\s+([A-Za-z_]\w*)\s*=\s*(#{STRING})\s*;/
    KEY       = /(?:#{STRING}|nameof\s*\(\s*(?:\w+\s*\.\s*)*\w+\s*\)|[A-Za-z_]\w*)/
    READ      = /(?:\b(?:Request|request)\s*\??\.\s*(Query|Headers|Cookies|Form)\s*\??\s*(?:\[|\.\s*(?:TryGetValue|ContainsKey)\s*\()|\.\s*(?:Try)?GetProperty\s*\()\s*(#{KEY})\s*(?=[\]),])/
    LOCATIONS = {"Query" => "query", "Headers" => "header", "Cookies" => "cookie", "Form" => "form"}

    def constants(lexer : CSharpLexer) : Hash(String, String)
      values = {} of String => String
      lexer.code_source.scan(CONSTANT) do |match|
        next if lexer.masked[match.begin] == ' '
        value = CSharpDecl.literal(match[2]) || next
        values[match[1]] = value
      end
      values
    end

    def each_key(lexer : CSharpLexer, &)
      code = lexer.code_source
      expressions = nil.as(CSharpLexer?)
      code.scan(READ) do |match|
        if lexer.masked[match.begin] == ' '
          next unless code.includes?('$')
          visible = expressions || CSharpLexer.new(code, expose_interpolations: true)
          expressions = visible
          next if visible.masked[match.begin] == ' '
        end
        key = match[2]
        location = match[1]?.try { |name| LOCATIONS[name] } || "json"
        if value = CSharpDecl.literal(key)
          yield location, value, false
        elsif name = key.match(/\b(\w+)\s*\)\z/)
          yield location, name[1], false
        else
          yield location, key, true
        end
      end
    end
  end
end
