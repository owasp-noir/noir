require "./swift_source_index"

module Noir::SwiftRequestExtractor
  extend self

  alias Rules = Hash(Tuple(Int32, String, Char), String)
  alias Field = Tuple(String, String)

  SUBSCRIPT = /(?<![\w.$])([\w$]+)((?:\s*\.\s*[\w$]+)+)\s*\[/

  # Rules describe accessor syntax and parameter kinds. Receiver names come
  # from the handler signature, rather than assuming req or request.
  def extract(source : String, rules : Rules, parameters : Array(String),
              lexer : Noir::SwiftLexer? = nil) : Array(Field)
    view = lexer || Noir::SwiftLexer.for(source)
    fields = [] of Field
    view.code_source.scan(SUBSCRIPT) do |match|
      receiver = match[1]
      position = parameters.index(receiver) || next
      next unless view.masked[match.begin(1), receiver.size].join == receiver
      member = match[2].gsub(/\s+/, "").lchop('.')
      kind = rules[{position, member, '['}]? || next
      open = match.end - 1
      finish = view.matching_delimiter(open) || next
      key = Noir::SwiftSourceIndex.string_literal(view.code_chars[(open + 1)...finish].join.strip) || next
      fields << {key, kind}
    end
    fields.uniq
  end
end
