require "../../../models/analyzer"
require "../../../miniparsers/dart_callee_extractor"
require "../../../utils/top_level_split"
require "./dart_helper"

module Analyzer::Dart
  # Serverpod is an RPC-style backend framework. Server endpoints are
  # Dart classes that extend `Endpoint` (or `StreamingEndpoint`); each
  # public method takes a `Session` as its first parameter and is
  # exposed to clients as a callable RPC. The class name's `Endpoint`
  # suffix is dropped and the first character is lowercased to derive
  # the endpoint name (`OrderEndpoint` → `order`).
  #
  # Serverpod dispatches every call as a `POST` to `/<endpointName>`
  # with the method name and arguments encoded in the body. We surface
  # each method as `POST /<endpointName>/<methodName>` so individual
  # RPCs are visible in the output, with the non-`Session` arguments
  # reported as JSON body params.
  class Serverpod < Analyzer
    analyzer_for "dart_serverpod"

    HTTP_METHOD         = "POST"
    RESERVED_DART_NAMES = %w[if else for while switch case return try catch finally throw new const final var late void await async assert]
    # `Method.<verb>` constants accepted by `Route`'s `methods:` set.
    WEB_METHOD_MAP = {
      "get"     => "GET",
      "post"    => "POST",
      "put"     => "PUT",
      "patch"   => "PATCH",
      "delete"  => "DELETE",
      "head"    => "HEAD",
      "options" => "OPTIONS",
    }
    alias MethodParam = NamedTuple(name: String, type: String)
    alias RouteClass = NamedTuple(methods: Array(String), file: String, line: Int32, callees: Array(Noir::DartCalleeExtractor::Entry))
    alias RouteClassKey = Tuple(String, String)
    alias Registration = NamedTuple(base_path: String, class_name: String, path: String)

    def analyze
      include_callee = callees_needed?
      route_classes = {} of RouteClassKey => RouteClass
      registrations = [] of Registration

      all_files.each do |path|
        next unless path.ends_with?(".dart")
        # `test/integration/*_endpoint_test.dart` exercises endpoints but
        # is not itself a server surface.
        next if Helper.test_path?(path, base_paths)

        content = read_file_content(path)
        index = Noir::DartSourceIndex.new(content)
        process_file(path, content, index, include_callee)
        collect_web_routes(path, content, index, include_callee, route_classes, registrations)
      end

      emit_web_routes(route_classes, registrations)

      @result
    end

    # Serverpod's web server exposes plain HTTP endpoints through `Route`
    # subclasses wired with `pod.webServer.addRoute(MyRoute(), '/path')`.
    # These live alongside the RPC endpoints but are easy to miss because
    # the class and its registration sit in different files. We collect
    # both halves here and join them in `emit_web_routes`.
    private def collect_web_routes(path : String,
                                   content : String,
                                   index : Noir::DartSourceIndex,
                                   include_callee : Bool,
                                   route_classes : Hash(RouteClassKey, RouteClass),
                                   registrations : Array(Registration))
      base_path = configured_base_for(path)
      index.code.scan(/class\s+([A-Z][A-Za-z0-9_]*)(?:\s*<[^>]*>)?\s+extends\s+(?:Widget|Component)?Route\b/) do |match|
        class_name = match[1]
        match_start = match.begin(0)
        brace = index.code.index('{', match.end(0))
        next unless brace && (finish = index.pairs[brace]?)
        body_start = brace + 1
        body = index.offsets.slice(body_start, finish)

        line = line_number_for_index(content, match_start)
        methods = web_route_methods(body)
        callees = include_callee ? web_handler_callees(path, body, body_start, content) : [] of Noir::DartCalleeExtractor::Entry
        route_classes[{base_path, class_name}] = {methods: methods, file: path, line: line, callees: callees}
      end

      index.calls.each do |call|
        next unless call.name == "addRoute"
        args = index.arguments(call)
        next if args.size < 2

        class_name = registered_class_name(args[0])
        next unless class_name
        route_path = Helper.extract_string_literal(args[1])
        next unless route_path
        registrations << {base_path: base_path, class_name: class_name, path: Noir::URLPath.normalize(route_path)}
      end
    end

    # `methods: {Method.post, Method.get}` declared in the constructor.
    # `Route` defaults to GET when the set is omitted.
    private def web_route_methods(body : String) : Array(String)
      verbs = [] of String
      specified = false
      source_chars = body.chars
      code_chars = Noir::DartComments.strip(body, mask_literals: true).chars
      body.scan(/methods\s*:\s*\{([^}]*)\}/) do |m|
        next unless Noir::DartComments.code_at?(source_chars, code_chars, m.begin(0))
        specified = true

        method_set = m[1]
        set_source_chars = method_set.chars
        set_code_chars = Noir::DartComments.strip(method_set, mask_literals: true).chars
        method_set.scan(/Method\.([a-z]+)/) do |mm|
          next unless Noir::DartComments.code_at?(set_source_chars, set_code_chars, mm.begin(0))

          verb = WEB_METHOD_MAP[mm[1]]?
          verbs << verb if verb
        end
      end
      return [] of String if specified && verbs.empty?
      specified ? verbs.uniq : ["GET"]
    end

    private def registered_class_name(arg : String) : String?
      stripped = arg.strip
      stripped = stripped.sub(/\A(?:const|new)\s+/, "")
      m = stripped.match(/\A([A-Z][A-Za-z0-9_]*)/)
      return unless m
      name = m[1]
      # `StaticRoute` / `RouteStaticDirectory` serve files, not handlers.
      return if name.includes?("Static")
      name
    end

    private def web_handler_callees(path : String,
                                    class_body : String,
                                    class_body_start : Int32,
                                    file_content : String) : Array(Noir::DartCalleeExtractor::Entry)
      index = Noir::DartSourceIndex.new(class_body)
      handler = index.calls.find { |call| call.name.in?("handleCall", "build") && index.declaration?(call) }
      return [] of Noir::DartCalleeExtractor::Entry unless handler
      start_byte = index.offsets.byte(handler.close + 1)
      body_info = Noir::DartCalleeExtractor.extract_body_after(class_body, start_byte)
      return [] of Noir::DartCalleeExtractor::Entry unless body_info
      body, body_start, _ = body_info
      body_start_char = class_body.byte_index_to_char_index(body_start) || 0
      start_line = line_number_for_index(file_content, class_body_start + body_start_char)
      Noir::DartCalleeExtractor.callees_for_body(body, path, start_line)
    end

    private def emit_web_routes(route_classes : Hash(RouteClassKey, RouteClass),
                                registrations : Array(Registration))
      # The same `(class, path)` can be registered more than once (e.g. a
      # route re-added across environments); emit each surface only once.
      registrations.uniq.each do |reg|
        info = route_classes[{reg[:base_path], reg[:class_name]}]?
        next unless info
        info[:methods].each do |verb|
          details = Details.new(PathInfo.new(info[:file], info[:line]))
          endpoint = Endpoint.new(reg[:path], verb, [] of Param, details)
          Noir::DartCalleeExtractor.attach_to(endpoint, info[:callees])
          @result << endpoint
        end
      end
    end

    private def process_file(path : String,
                             content : String,
                             index : Noir::DartSourceIndex,
                             include_callee : Bool)
      lines = Helper::LineIndex.new(content)
      index.code.scan(/class\s+([A-Z][A-Za-z0-9_]*)(?:\s*<[^>]*>)?\s+extends\s+(?:StreamingEndpoint|Endpoint)\b/) do |match|
        class_name = match[1]
        match_start = match.begin(0)
        brace = index.code.index('{', match.end(0))
        next unless brace && (finish = index.pairs[brace]?)
        body_start = brace + 1
        body = index.offsets.slice(body_start, finish)
        line_number = lines.line_for(match_start)
        endpoint_name = endpoint_name_for(class_name)
        process_class_body(path, endpoint_name, body, body_start, content, lines, line_number, include_callee)
      end
    end

    private def endpoint_name_for(class_name : String) : String
      base = class_name
      base = base[0...(base.size - "Endpoint".size)] if base.ends_with?("Endpoint") && base.size > "Endpoint".size
      return class_name.downcase if base.empty?
      base[0].downcase.to_s + base[1..]
    end

    private def process_class_body(path : String,
                                   endpoint_name : String,
                                   body : String,
                                   body_start : Int32,
                                   file_content : String,
                                   lines : Helper::LineIndex,
                                   fallback_line : Int32,
                                   include_callee : Bool)
      index = Noir::DartSourceIndex.new(body)
      chars = index.code.chars
      index.calls.each do |call|
        next if call.scope || call.receiver || call.name.starts_with?("_")
        next unless session_parameter?(chars, call.open + 1)
        params = parse_method_params(index.offsets.slice(call.open + 1, call.close))
        line = lines.line_for(body_start + call.open)
        line = fallback_line if line <= 0
        callees = include_callee ? callees_for_method_body(path, body, body_start, call.close, file_content) : [] of Noir::DartCalleeExtractor::Entry
        emit_endpoint(path, endpoint_name, call.name, params, line, callees)
      end
    end

    private def session_parameter?(chars : Array(Char), start_index : Int32) : Bool
      index = start_index
      while index < chars.size && chars[index].whitespace?
        index += 1
      end

      session = "Session"
      offset = 0
      while offset < session.size
        return false unless chars[index + offset]? == session[offset]
        offset += 1
      end
      index += session.size
      return false unless index < chars.size && chars[index].whitespace?
      while index < chars.size && chars[index].whitespace?
        index += 1
      end
      return false unless index < chars.size

      char = chars[index]
      char == '_' || ('A' <= char && char <= 'Z') || ('a' <= char && char <= 'z')
    end

    private def parse_method_params(params_text : String) : Array(MethodParam)
      result = [] of MethodParam
      optional_text = Noir::DartComments.strip(params_text)
      parts = Helper.split_top_level_args(optional_text).flat_map do |raw|
        part = raw.strip
        if (part.starts_with?('[') && part.ends_with?(']')) || (part.starts_with?('{') && part.ends_with?('}'))
          Helper.split_top_level_args(part[1...-1])
        else
          [raw]
        end
      end
      parts.each do |raw|
        part = raw.strip
        next if part.empty?
        part = part.sub(/^required\s+/, "")
        part = part.split('=').first.strip
        last_space = last_top_level_space(part)
        next unless last_space
        type = part[0...last_space].strip
        name = part[(last_space + 1)..].strip
        next if name.empty? || type.empty?
        next if type == "Session"
        result << {name: name, type: type}
      end
      result
    end

    private def last_top_level_space(text : String) : Int32?
      depth = 0
      last = nil.as(Int32?)
      text.each_char_with_index do |c, i|
        case c
        when '<'
          depth += 1
        when '>'
          depth -= 1 if depth > 0
        when ' ', '\t', '\n'
          last = i if depth == 0
        else
          # ignore
        end
      end
      last
    end

    private def emit_endpoint(path : String,
                              endpoint_name : String,
                              method_name : String,
                              params : Array(MethodParam),
                              line : Int32,
                              callees : Array(Noir::DartCalleeExtractor::Entry) = [] of Noir::DartCalleeExtractor::Entry)
      url = "/#{endpoint_name}/#{method_name}"
      details = Details.new(PathInfo.new(path, line))
      endpoint_params = params.map { |p| Param.new(p[:name], p[:type], "json") }
      endpoint = Endpoint.new(url, HTTP_METHOD, endpoint_params, details)
      Noir::DartCalleeExtractor.attach_to(endpoint, callees)
      @result << endpoint
    end

    private def callees_for_method_body(path : String,
                                        class_body : String,
                                        class_body_start : Int32,
                                        close_paren : Int32,
                                        file_content : String) : Array(Noir::DartCalleeExtractor::Entry)
      start_byte = class_body.char_index_to_byte_index(close_paren + 1)
      return [] of Noir::DartCalleeExtractor::Entry unless start_byte
      body_info = Noir::DartCalleeExtractor.extract_body_after(class_body, start_byte)
      return [] of Noir::DartCalleeExtractor::Entry unless body_info

      body, body_start, _ = body_info
      body_start_char = class_body.byte_index_to_char_index(body_start) || 0
      start_line = line_number_for_index(file_content, class_body_start + body_start_char)
      Noir::DartCalleeExtractor.callees_for_body(body, path, start_line)
    end
  end
end
