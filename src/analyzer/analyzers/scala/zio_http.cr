require "../../engines/scala_engine"

module Analyzer::Scala
  class ZioHttp < ScalaEngine
    analyzer_for "scala_zio_http"

    HTTP_METHODS   = %w[GET POST PUT DELETE PATCH HEAD OPTIONS]
    MATCHER_IDENTS = %w[int long string uuid boolean bool trailing]

    def analyze_file(path : String) : Array(Endpoint)
      content = read_file_content(path)
      return [] of Endpoint unless content.includes?("Method")
      endpoints = [] of Endpoint
      include_callee = callees_needed?
      Noir::ScalaSyntax.parse(content) do |root|
        root.each("infix_expression", "call_expression") do |node|
          if node.operator == "->"
            route = node.field("left") || next
            handler = node.field("right")
          elsif node.kind == "call_expression" && node.name == "Endpoint"
            route = node.args.first? || next
          else
            next
          end

          parts = route.operands("/")
          first = parts.shift? || next
          if first.function.text == "RoutePattern.fromMethod"
            first = first.args.first? || next
          elsif parts.empty?
            next
          end
          next unless first.field("value").try(&.text) == "Method"
          method = first.name
          next unless HTTP_METHODS.includes?(method)

          segments = [] of String
          params = [] of String
          parts.each do |part|
            if literal = part.string_value
              segments.concat(literal.split('/').reject(&.empty?))
            elsif MATCHER_IDENTS.includes?(part.name.downcase)
              name = part.args.first?.try(&.string_value) || default_param_name(params.size)
              segments << "{#{name}}"
              params << name
            end
          end
          endpoint = create_endpoint("/" + segments.join("/"), method, path, route.row + 1)
          params.each { |name| endpoint.push_param(Param.new(name, "", "path")) }
          if handler
            if body = handler.body || (handler if handler.kind == "block")
              text = body.text.lchop('{').rchop('}')
              extract_params_from_block(endpoint, Noir::ScalaLexer.new(text).code.join)
              if include_callee
                callees = Noir::ScalaCalleeExtractor.callees_for_body(text, path, body.row + 1)
                attach_scala_callees(endpoint, callees)
              end
            end
          else
            node.chain.each_call do |codec|
              next unless codec.name.in?("query", "header")
              key = codec.args.first?.try(&.string_value) || next
              endpoint.push_param(Param.new(key, "", codec.name))
            end
          end
          endpoints << endpoint
        end
      end
      endpoints
    end

    private def default_param_name(index : Int32) : String
      index == 0 ? "id" : "id#{index + 1}"
    end

    private def extract_params_from_block(endpoint : Endpoint, block : String)
      # Request body: req.body.to[Type] / request.body.to[Type]
      if entity_match = block.match(/(?:req|request)\.body\.to\[([^\]]+)\]/)
        endpoint.push_param(Param.new("body", entity_match[1], "json"))
      elsif block.match(/(?:req|request)\.body(?:\.as[A-Za-z_]\w*|\.asString|\.asArray|\.asMultipart)?/)
        unless endpoint.params.any? { |p| p.name == "body" }
          endpoint.push_param(Param.new("body", "", "json"))
        end
      end

      # Query parameters: req.url.queryParam("name"), req.queryParam("name"), queryParams("name")
      block.scan(/queryParam(?:s|ToList|OrElse)?\s*\(\s*['"]([^'"]+)['"]\s*\)/) do |match|
        name = match[1]
        endpoint.push_param(Param.new(name, "", "query"))
      end

      # Headers: req.headers.get("X-Foo"), req.headers.header("X-Foo")
      block.scan(/headers\.(?:get|header|rawHeader)\s*\(\s*['"]([^'"]+)['"]\s*\)/) do |match|
        name = match[1]
        endpoint.push_param(Param.new(name, "", "header"))
      end

      # Header objects read off the request: a bare reference like
      # `req.header(Header.Authorization)`. Skip construction/builder forms —
      # `Header.ContentType(MediaType…)` or `Header.ContentDisposition.attachment(…)`
      # — which set RESPONSE headers, not request params (the `(?![\w(.])` guard).
      block.scan(/Header\.([A-Z][A-Za-z0-9]+)(?![\w(.])/) do |match|
        typed_name = humanize_header(match[1])
        endpoint.push_param(Param.new(typed_name, "", "header"))
      end
    end

    # Convert ZIO HTTP typed header names like `XRequestId` to canonical `X-Request-Id`.
    private def humanize_header(name : String) : String
      parts = [] of String
      buffer = String::Builder.new
      name.each_char do |ch|
        if ch.uppercase? && buffer.bytesize > 0
          parts << buffer.to_s
          buffer = String::Builder.new
        end
        buffer << ch
      end
      parts << buffer.to_s if buffer.bytesize > 0
      parts.join("-")
    end

    private def create_endpoint(path : String, method : String, source : String, line_number : Int32)
      details = Details.new(PathInfo.new(source, line_number))
      Endpoint.new(path, method, [] of Param, details)
    end
  end
end
