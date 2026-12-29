require "../../engines/scala_engine"

module Analyzer::Scala
  class ZioHttp < ScalaEngine
    analyzer_for "scala_zio_http"

    alias Syntax = Noir::ScalaSyntax

    HTTP_METHODS   = %w[GET POST PUT DELETE PATCH HEAD OPTIONS TRACE CONNECT]
    MATCHER_IDENTS = %w[int long string uuid boolean bool trailing]
    QUERY_READS    = %w[queryParam queryParams queryParamTo queryParamsTo queryParamToList queryParamOrElse queryParamToOrElse]

    def analyze_file(path : String) : Array(Endpoint)
      content = read_file_content(path)
      endpoints = [] of Endpoint
      return endpoints unless content.includes?("Method")
      declarative = content.includes?("Endpoint")
      return endpoints unless declarative || content.includes?("->")
      include_callee = callees_needed?
      Noir::ScalaSyntax.parse(content) do |root|
        root.each("infix_expression", "call_expression") do |node|
          if node.kind == "infix_expression" && node.field("operator").try(&.text?("->"))
            route = node.field("left") || next
            handler = node.field("right")
          elsif declarative && node.kind == "call_expression" && node.name == "Endpoint"
            route = node.first_arg || next
          else
            next
          end

          endpoint = route_endpoint(route, path) || next
          if handler
            read_handler(endpoint, handler, path, include_callee)
          else
            add_input_codecs(endpoint, node)
          end
          endpoints << endpoint
        end
      end
      endpoints
    end

    private def route_endpoint(route : Syntax, path : String) : Endpoint?
      parts = route.operands("/")
      first = parts.shift? || return
      if first.kind == "call_expression" && first.function.text.in?("RoutePattern.fromMethod", "zio.http.RoutePattern.fromMethod")
        first = first.first_arg || return
      elsif parts.empty?
        # Method.GET -> "label" in a Map is not a route.
        return
      end
      owner = first.receiver || return
      return unless owner.text?("Method") || owner.text?("zio.http.Method")
      method = first.name
      return unless HTTP_METHODS.includes?(method)

      url = String::Builder.new
      names = [] of String
      parts.each do |part|
        if literal = part.literal_key
          literal.split('/') { |segment| url << '/' << segment unless segment.empty? }
        elsif part.text?("Root") || part.text?("PathCodec.empty") || part.text?("zio.http.codec.PathCodec.empty")
          next
        else
          # Never shorten a route by deleting an unknown segment.
          name = capture_name(part, names.size) || return
          names << name
          url << "/{" << name << '}'
        end
      end
      url << '/' if url.empty?
      endpoint = Endpoint.new(url.to_s, method, Details.new(PathInfo.new(path, route.row + 1)))
      names.each { |name| endpoint.push_param(Param.new(name, "", "path")) }
      endpoint
    end

    private def capture_name(part : Syntax, index : Int32) : String?
      fn = part.function
      while fn.name.in?("transform", "transformOrFail")
        part = fn.receiver.try(&.unwrapped) || return
        fn = part.function
      end
      if receiver = fn.receiver
        return unless receiver.text?("PathCodec") || receiver.text?("zio.http.codec.PathCodec")
      end
      return unless MATCHER_IDENTS.includes?(fn.name.downcase)
      part.first_arg.try(&.unwrapped.literal_key) || (index == 0 ? "id" : "id#{index + 1}")
    end

    # Only input applications on the endpoint receiver contribute keys.
    # The same codec names can appear in output schemas or example data.
    private def add_input_codecs(endpoint : Endpoint, declaration : Syntax)
      declaration.each_chained_call do |call|
        name = call.name
        next unless name.in?("query", "header", "in", "inCodec")
        input = call.first_arg.try(&.unwrapped) || next
        if key = input.literal_key
          endpoint.push_param(Param.new(key, "", name)) if name.in?("query", "header")
        else
          add_codec_keys(endpoint, input)
        end
      end
    end

    # Follow codec composition and decorators, leaving transform callbacks
    # and other arguments alone. Keep deeply nested compositions iterative.
    private def add_codec_keys(endpoint : Endpoint, input : Syntax)
      pending = [input]
      while part = pending.pop?
        node = part.unwrapped
        if node.kind == "infix_expression" && node.operator.in?("++", "|")
          node.field("right").try { |right| pending << right }
          node.field("left").try { |left| pending << left }
          next
        end
        fn = node.function
        receiver = fn.receiver
        name = fn.name
        if name.in?("query", "header")
          next if receiver && !codec_owner?(receiver, name)
          key = node.first_arg.try(&.unwrapped.literal_key) || next
          endpoint.push_param(Param.new(key, "", name))
        elsif receiver
          pending << receiver
        end
      end
    end

    private def codec_owner?(receiver : Syntax, name : String) : Bool
      case receiver.text
      when "HttpCodec", "zio.http.codec.HttpCodec"     then true
      when "QueryCodec", "zio.http.codec.QueryCodec"   then name == "query"
      when "HeaderCodec", "zio.http.codec.HeaderCodec" then name == "header"
      else                                                  false
      end
    end

    private def read_handler(endpoint : Endpoint, handler : Syntax, path : String, include_callee : Bool)
      # A response transformation can have its own lambda. Follow the
      # receiver back to the handler without reading the mapper as input.
      handler = handler.unwrapped
      while fn = handler.field("function")
        break unless fn.kind.in?("field_expression", "generic_function")
        break unless fn.name.in?("map", "mapError", "mapZIO", "mapBoth", "tap", "tapError")
        handler = fn.function.receiver.try(&.unwrapped) || return
      end
      body = handler.body || (handler if handler.kind == "block")
      unless body
        body = handler.first_arg.try(&.unwrapped) || return
        return unless body.kind == "lambda_expression"
      end
      extract_params_from_block(endpoint, body, handler)
      if include_callee
        text = body.text.lchop('{').rchop('}')
        callees = Noir::ScalaCalleeExtractor.callees_for_body(text, path, body.row + 1)
        attach_scala_callees(endpoint, callees)
      end
    end

    private def extract_params_from_block(endpoint : Endpoint, body : Syntax, handler : Syntax)
      first = body.kind == "block" ? body.first_child : body
      scope = first && first.kind == "lambda_expression" ? first : body
      params = scope.field("parameters") || handler.field("arguments").try(&.field("lambda_start"))
      request = params.try { |bindings| request_name(bindings) }
      return if params && !request
      raw_body = false
      body_type = nil
      scope.each_in_scope(request, "call_expression", "field_expression", "generic_function") do |node|
        case node.kind
        when "field_expression"
          raw_body = true if node.field("field").try(&.text?("body")) && request?(node.receiver, request)
        when "generic_function"
          fn = node.function
          next unless fn.field("field").try(&.text?("to"))
          receiver = fn.receiver.try(&.unwrapped) || next
          if receiver.field("field").try(&.text?("body")) && request?(receiver.receiver, request)
            body_type ||= node.type_argument
          end
        when "call_expression"
          add_request_param(endpoint, node, request)
        end
      end
      endpoint.push_param(Param.new("body", body_type.to_s, "json")) if body_type || raw_body
    end

    # A typed path capture or response called req is not the request.
    # Accept a lone inferred parameter or a conventional name in a tuple.
    private def request_name(bindings : Syntax) : String?
      return bindings.text if bindings.kind == "identifier"
      inferred = nil
      single = nil
      count = 0
      bindings.each_child do |binding|
        count += 1
        if type = binding.field("type")
          return binding.field("name").try(&.text) if type.text?("Request") || type.text?("zio.http.Request")
        elsif name = binding.field("name")
          single = name
          inferred = name if name.text?("req") || name.text?("request")
        end
      end
      (count == 1 ? single : inferred).try(&.text)
    end

    private def request?(node : Syntax?, request : String?) : Bool
      ref = node.try(&.unwrapped) || return false
      return false unless ref.kind == "identifier"
      request ? ref.text?(request) : ref.text?("req") || ref.text?("request")
    end

    private def query_source?(node : Syntax, request : String?) : Bool
      return true if request?(node, request)
      return false unless node.field("field").try(&.text?("url"))
      request?(node.receiver, request)
    end

    private def add_request_param(endpoint : Endpoint, node : Syntax, request : String?)
      fn = node.function
      receiver = fn.receiver.try(&.unwrapped) || return
      name = fn.name
      if QUERY_READS.includes?(name) && query_source?(receiver, request)
        type = "query"
      elsif name == "get" && receiver.name == "queryParams" && (source = receiver.receiver) && query_source?(source.unwrapped, request)
        type = "query"
      elsif (name == "header" && request?(receiver, request)) ||
            (name.in?("get", "header", "rawHeader") && receiver.name == "headers" && request?(receiver.receiver, request))
        type = "header"
      else
        return
      end
      arg = node.first_arg.try(&.unwrapped) || return
      key = arg.literal_key
      if type == "header" && arg.receiver.try(&.text).in?("Header", "zio.http.Header")
        key = humanize_header(arg.name)
      end
      endpoint.push_param(Param.new(key, "", type)) if key
    end

    # Preserve the wire spelling of acronyms in ZIO header object names.
    private def humanize_header(name : String) : String
      case name
      when "ETag", "TE", "DNT" then name
      when "WWWAuthenticate"   then "WWW-Authenticate"
      when .starts_with?("SecWebSocket")
        "Sec-WebSocket-" + name.lchop("SecWebSocket")
      else
        name.gsub(/(?<!\A)(?=[A-Z])/, "-")
      end
    end
  end
end
