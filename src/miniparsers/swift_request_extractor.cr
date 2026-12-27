require "./swift_source_index"

module Noir::SwiftRequestExtractor
  extend self

  alias Rules = Hash(Tuple(Int32, String, Char), String)
  alias Field = Tuple(String, String)

  ACCESSOR = /(?<![\w.$])([\w$]+)((?:\s*\.\s*[\w$]+)+)\s*(\[|\()?/

  # Standard Swift HTTP field constants only. A custom static member
  # need not have the same wire name as its Swift spelling.
  HEADER_NAMES = {
    "accept" => "Accept", "acceptEncoding" => "Accept-Encoding", "acceptLanguage" => "Accept-Language",
    "authorization" => "Authorization", "cacheControl" => "Cache-Control", "contentLength" => "Content-Length",
    "contentType" => "Content-Type", "cookie" => "Cookie", "host" => "Host", "origin" => "Origin",
    "referer" => "Referer", "userAgent" => "User-Agent", "ifNoneMatch" => "If-None-Match",
    "ifModifiedSince" => "If-Modified-Since", "range" => "Range",
  }

  private def header_name(text : String) : String?
    if match = text.match(/\A(?:HTTPField\.Name|HTTPHeaders\.Name)?\.(\w+)\z/)
      HEADER_NAMES[match[1]]?
    end
  end

  # Rules describe accessor syntax and parameter kinds. Receiver names come
  # from the handler signature, rather than assuming req or request.
  def extract(source : String, rules : Rules, parameters : Array(String),
              lexer : Noir::SwiftLexer? = nil,
              visible : Proc(String, Int32, Bool)? = nil) : Array(Field)
    view = lexer || Noir::SwiftLexer.for(source)
    fields = [] of Field
    view.scan_syntax(ACCESSOR) do |match, start, stop|
      receiver = match[1]
      position = parameters.index(receiver) || next
      member = match[2].lchop('.')
      member = member.gsub(/\s+/, "").lchop('.') if member.matches?(/\s/)
      delimiter = match[3]?.try(&.[0]) || '\0'
      kind = rules[{position, member, delimiter}]? || rules[{position, member.partition('.')[0], '\0'}]?
      next unless kind
      next if visible && !visible.call(receiver, start)
      if kind == "json"
        fields << {"body", kind}
        next
      end
      open = stop - 1
      finish = view.matching_delimiter(open) || next
      text = view.code_chars[(open + 1)...finish].join
      mask = view.masked[(open + 1)...finish].join
      arguments = Noir::SwiftSourceIndex.arguments(text, mask)
      selector = arguments.find(&.label.in?("at", "name")) || arguments.find(&.label.nil?)
      next unless selector
      key = selector.literal
      key ||= header_name(selector.text) if kind == "header"
      next unless key
      fields << {key, kind}
    end
    fields.uniq
  end
end
