require "./swift_source_index"

module Noir::SwiftRequestExtractor
  extend self

  alias Rules = Hash(Tuple(Int32, String, Char), String)
  alias Field = Tuple(String, String)

  ACCESSOR = /(?<![\w.$])([\w$]+)((?:\s*\.\s*[\w$]+)+)\s*(\[|\()?/

  # Rules describe accessor syntax and parameter kinds. Receiver names come
  # from the handler signature, rather than assuming req or request.
  def extract(source : String, rules : Rules, parameters : Array(String),
              lexer : Noir::SwiftLexer? = nil,
              visible : Proc(String, Int32, Bool)? = nil) : Array(Field)
    view = lexer || Noir::SwiftLexer.for(source)
    fields = [] of Field
    view.code_source.scan(ACCESSOR) do |match|
      receiver = match[1]
      position = parameters.index(receiver) || next
      next unless view.masked[match.begin(1), receiver.size].join == receiver
      member = match[2].gsub(/\s+/, "").lchop('.')
      delimiter = match[3]?.try(&.[0]) || '\0'
      kind = rules[{position, member, delimiter}]? || rules[{position, member.split('.').first, '\0'}]?
      next unless kind
      next if visible && !visible.call(receiver, match.begin(1))
      if kind == "json"
        fields << {"body", kind}
        next
      end
      open = match.end - 1
      finish = view.matching_delimiter(open) || next
      arguments = Noir::SwiftSourceIndex.arguments(view.code_chars[(open + 1)...finish].join)
      selector = arguments.find { |arg| arg.label.in?("at", "name") } || arguments.find(&.label.nil?)
      key = selector.try(&.literal) || next
      fields << {key, kind}
    end
    fields.uniq
  end
end
