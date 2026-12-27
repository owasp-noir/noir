require "./swift_source_index"

module Noir::SwiftRequestExtractor
  extend self

  alias Rules = Hash(Tuple(Int32, String, Char), String)
  alias Field = Tuple(String, String)
  alias Properties = Hash(Tuple(Int32, String), Field)

  ACCESSOR = /(?<![\w.$])([\w$]+)((?:\s*\.\s*[\w$]+)+|(?=\s*\[))\s*(\[|\()?/

  # Standard Swift HTTP field constants only. A custom static member
  # need not have the same wire name as its Swift spelling.
  HEADER_NAMES = {
    "accept" => "Accept", "acceptEncoding" => "Accept-Encoding", "acceptLanguage" => "Accept-Language",
    "authorization" => "Authorization", "cacheControl" => "Cache-Control", "contentLength" => "Content-Length",
    "contentType" => "Content-Type", "cookie" => "Cookie", "host" => "Host", "origin" => "Origin",
    "contentEncoding" => "Content-Encoding", "contentDisposition" => "Content-Disposition",
    "acceptCharset" => "Accept-Charset", "acceptRanges" => "Accept-Ranges",
    "ifMatch" => "If-Match", "ifRange" => "If-Range", "ifUnmodifiedSince" => "If-Unmodified-Since",
    "accessControlRequestMethod" => "Access-Control-Request-Method",
    "accessControlRequestHeaders" => "Access-Control-Request-Headers",
    "referer" => "Referer", "userAgent" => "User-Agent", "ifNoneMatch" => "If-None-Match",
    "ifModifiedSince" => "If-Modified-Since", "range" => "Range",
  }

  private def header_name(text : String) : String?
    if match = text.match(/\A(?:HTTPField\.Name|HTTPHeaders\.Name)?\.(\w+)\z/)
      HEADER_NAMES[match[1]]?
    end
  end

  # A subscript assignment supplies its own value. Comparisons still read
  # the incoming field, including when comments intervene.
  private def assignment?(view : SwiftLexer, offset : Int32) : Bool
    chars = view.code_chars
    while offset < chars.size && chars[offset].whitespace?
      offset += 1
    end
    chars[offset]? == '=' && chars[offset + 1]? != '='
  end

  # Rules describe accessor syntax and parameter kinds. Receiver names come
  # from the handler signature, rather than assuming req or request.
  def extract(source : String, rules : Rules, parameters : Array(String),
              lexer : Noir::SwiftLexer? = nil,
              index : SwiftSourceIndex? = nil, root : Int32? = nil, properties : Properties? = nil) : Array(Field)
    view = lexer || Noir::SwiftLexer.for(source)
    fields = [] of Field
    view.scan_syntax(ACCESSOR) do |match, start, stop|
      previous = start - 1
      while previous >= 0 && view.code_chars[previous].whitespace?
        previous -= 1
      end
      next if previous >= 0 && view.masked[previous] == '.'
      receiver = match[1]
      if index && root
        position, prefix = index.request_origin(receiver, root, root + 1 + start, parameters) || next
      else
        position = parameters.index(receiver) || next
        prefix = ""
      end
      member = match[2]
      member = member.gsub(/\s+/, "") if member.each_char.any?(&.whitespace?)
      member = member.empty? ? prefix.rchop('.') : prefix + member.lchop('.')
      delimiter = match[3]?.try(&.[0]) || '\0'
      if properties && delimiter == '\0' && (field = properties[{position, member}]?)
        fields << field unless assignment?(view, stop)
        next
      end
      kind = rules[{position, member, delimiter}]?
      if !kind && (dot = member.byte_index('.'))
        kind = rules[{position, member.byte_slice(0, dot), '\0'}]?
      end
      next unless kind
      if kind == "body"
        fields << {"body", "json"}
        next
      end
      open = stop - 1
      finish = view.matching_delimiter(open) || next
      next if delimiter == '[' && assignment?(view, finish + 1)
      text = view.code_slice(open + 1, finish)
      if key = Noir::SwiftSourceIndex.string_literal(text.strip)
        fields << {key, kind}
        next
      end
      mask = view.masked_slice(open + 1, finish)
      arguments = Noir::SwiftSourceIndex.arguments(text, mask)
      selector = arguments.find(&.label.in?("at", "name")) || arguments.find(&.label.nil?)
      next unless selector
      key = selector.literal
      if !key && selector.label == "at" && selector.text.starts_with?('[') && selector.text.ends_with?(']')
        components = SwiftSourceIndex.arguments(selector.text[1...-1])
        key = components.first.literal if components.size == 1 && !components.first.label
      end
      key ||= header_name(selector.text) if kind == "header"
      next unless key
      fields << {key, kind}
    end
    fields.uniq
  end
end
