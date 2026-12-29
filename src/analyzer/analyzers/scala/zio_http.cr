require "../../engines/scala_engine"

module Analyzer::Scala
  class ZioHttp < ScalaEngine
    analyzer_for "scala_zio_http"

    alias Syntax = Noir::ScalaSyntax

    HTTP_METHODS   = %w[GET POST PUT DELETE PATCH HEAD OPTIONS]
    MATCHER_IDENTS = %w[int long string uuid boolean bool trailing]

    def analyze_file(path : String) : Array(Endpoint)
      content = read_file_content(path)
      return [] of Endpoint unless content.includes?("Method") && (content.includes?("->") || content.includes?("Endpoint"))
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
            if body = handler.body || (handler if handler.kind == "block") || handler.args.find { |arg| arg.kind == "lambda_expression" }
              extract_params_from_block(endpoint, body, handler)
              if include_callee
                text = body.text.lchop('{').rchop('}')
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

    private def extract_params_from_block(endpoint : Endpoint, body : Syntax, handler : Syntax)
      first = body.kind == "block" ? body.children.first? : body
      scope = first && first.kind == "lambda_expression" ? first : body
      params = handler.field("arguments").try(&.field("lambda_start")) || scope.field("parameters")
      request = params.try { |bindings| request_name(bindings) }
      raw_body = false
      body_type = nil
      scope.each_in_scope(request, "call_expression", "field_expression", "generic_function") do |node|
        case node.kind
        when "field_expression"
          raw_body = true if node.name == "body" && request?(node.receiver, request)
        when "generic_function"
          fn = node.function
          receiver = fn.receiver || next
          if fn.name == "to" && receiver.name == "body" && request?(receiver.receiver, request)
            body_type ||= node.type_argument
          end
        when "call_expression"
          add_request_param(endpoint, node, request)
        end
      end
      endpoint.push_param(Param.new("body", body_type.to_s, "json")) if body_type || raw_body
    end

    # A handler can bind path captures before the request.
    private def request_name(bindings : Syntax) : String?
      return bindings.text if bindings.kind == "identifier"
      bindings.children.each do |binding|
        type = binding.field("type").try(&.text) || next
        return binding.field("name").try(&.text) if type.in?("Request", "zio.http.Request")
      end
      nil
    end

    private def request?(node : Syntax?, request : String?) : Bool
      return false unless node && node.kind == "identifier"
      request ? node.text == request : node.text.in?("req", "request")
    end

    private def query_source?(node : Syntax, request : String?) : Bool
      request?(node, request) || (node.name == "url" && request?(node.receiver, request))
    end

    private def add_request_param(endpoint : Endpoint, node : Syntax, request : String?)
      fn = node.function
      receiver = fn.receiver || return
      name = fn.name
      if name.in?("queryParam", "queryParams", "queryParamToList", "queryParamOrElse") && query_source?(receiver, request)
        type = "query"
      elsif name == "get" && receiver.name == "queryParams" && (source = receiver.receiver) && query_source?(source, request)
        type = "query"
      elsif (name == "header" && request?(receiver, request)) ||
            (name.in?("get", "header", "rawHeader") && receiver.name == "headers" && request?(receiver.receiver, request))
        type = "header"
      else
        return
      end
      arg = node.args.first? || return
      key = arg.literal_key
      if type == "header" && arg.receiver.try(&.text) == "Header"
        key = humanize_header(arg.name)
      end
      endpoint.push_param(Param.new(key, "", type)) if key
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
