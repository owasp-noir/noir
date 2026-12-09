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
        # Strip comments once and share the cleaned copy between the RPC
        # scan and the web-route scan.
        cleaned = strip_dart_comments(content)
        process_file(path, content, cleaned, include_callee)
        collect_web_routes(path, content, cleaned, include_callee, route_classes, registrations)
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
                                   cleaned : String,
                                   include_callee : Bool,
                                   route_classes : Hash(RouteClassKey, RouteClass),
                                   registrations : Array(Registration))
      base_path = configured_base_for(path)
      cleaned.scan(/class\s+([A-Z][A-Za-z0-9_]*)(?:\s*<[^>]*>)?\s+extends\s+(?:Widget|Component)?Route\b/) do |match|
        class_name = match[1]
        match_end = match.end(0)
        match_start = match.begin(0)
        next unless match_end && match_start

        body_info = extract_braced_block(cleaned, match_end)
        next unless body_info
        body, body_start = body_info

        line = line_number_for_index(content, match_start)
        methods = web_route_methods(body)
        callees = include_callee ? web_handler_callees(path, body, body_start, content) : [] of Noir::DartCalleeExtractor::Entry
        route_classes[{base_path, class_name}] = {methods: methods, file: path, line: line, callees: callees}
      end

      cleaned.scan(/\baddRoute\s*\(/) do |match|
        open_paren = (match.end(0) || 0) - 1
        close_paren = Helper.find_matching_paren(cleaned, open_paren)
        next unless close_paren
        args = split_top_level_commas(cleaned[(open_paren + 1)...close_paren])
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
      if m = body.match(/methods\s*:\s*\{([^}]*)\}/)
        m[1].scan(/Method\.([a-z]+)/) do |mm|
          verb = WEB_METHOD_MAP[mm[1]]?
          verbs << verb if verb
        end
      end
      verbs.empty? ? ["GET"] : verbs.uniq
    end

    private def registered_class_name(arg : String) : String?
      stripped = arg.strip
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
      m = class_body.match(/\b(?:handleCall|build)\s*\(/)
      return [] of Noir::DartCalleeExtractor::Entry unless m
      open_paren = (m.end(0) || 0) - 1
      close_paren = Helper.find_matching_paren(class_body, open_paren)
      return [] of Noir::DartCalleeExtractor::Entry unless close_paren

      # close_paren is a CHAR index (Helper.find_matching_paren is char-based); the
      # extractor scans/returns BYTE offsets. Convert at the boundary so the
      # body slice is correct and line_number_for_index (char-based) gets char offsets.
      start_byte = class_body.char_index_to_byte_index(close_paren + 1)
      return [] of Noir::DartCalleeExtractor::Entry unless start_byte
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

    private def process_file(path : String, content : String, cleaned : String, include_callee : Bool)
      lines = Helper::LineIndex.new(content)
      cleaned.scan(/class\s+([A-Z][A-Za-z0-9_]*)(?:\s*<[^>]*>)?\s+extends\s+(?:StreamingEndpoint|Endpoint)\b/) do |match|
        class_name = match[1]
        match_end = match.end(0)
        match_start = match.begin(0)
        next unless match_end && match_start

        body_info = extract_braced_block(cleaned, match_end)
        next unless body_info

        body, body_start = body_info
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
      depth = 0
      in_string = false
      string_quote = '\0'
      i = 0
      # Index once: slicing the remaining suffix at every `(` copies work
      # proportional to the remaining class body, and rebuilding `chars` in
      # `method_name_before` repeated a full pass for each endpoint method.
      offsets = Noir::CharOffsets.new(body)
      chars = offsets.chars

      while i < chars.size
        c = chars[i]

        if in_string
          if c == '\\' && i + 1 < chars.size
            i += 2
            next
          end
          in_string = false if c == string_quote
          i += 1
          next
        end

        case c
        when '"', '\''
          in_string = true
          string_quote = c
          i += 1
          next
        when '{'
          depth += 1
          i += 1
          next
        when '}'
          depth -= 1 if depth > 0
          i += 1
          next
        else
          # fall through
        end

        if depth == 0 && c == '('
          if session_parameter?(chars, i + 1)
            method_name = method_name_before(chars, i)
            if method_name && !method_name.empty? && !method_name.starts_with?("_")
              close_paren = Helper.find_matching_paren(body, i, offsets)
              if close_paren
                params_text = offsets.slice(i + 1, close_paren)
                params = parse_method_params(params_text)
                line = lines.line_for(body_start + i)
                line = fallback_line if line <= 0
                callees = include_callee ? callees_for_method_body(path, body, body_start, close_paren, file_content) : [] of Noir::DartCalleeExtractor::Entry
                emit_endpoint(path, endpoint_name, method_name, params, line, callees)
                i = close_paren + 1
                next
              end
            end
          end
        end

        i += 1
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

    private def method_name_before(chars : Array(Char), paren_idx : Int32) : String?
      back = paren_idx - 1
      while back >= 0 && chars[back].whitespace?
        back -= 1
      end
      name_end = back
      while back >= 0 && (chars[back].alphanumeric? || chars[back] == '_')
        back -= 1
      end
      name_start = back + 1
      return if name_start > name_end
      candidate = chars[name_start..name_end].join
      return if candidate.empty?
      return unless candidate[0].lowercase? || candidate[0] == '_'
      return if RESERVED_DART_NAMES.includes?(candidate)
      candidate
    end

    private def parse_method_params(params_text : String) : Array(MethodParam)
      result = [] of MethodParam
      stripped = params_text.gsub(/[\[\]{}]/, " ")
      split_top_level_commas(stripped).each do |raw|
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

    # Serverpod's argument lists carry Dart generics (`Future<List<Foo>>`) and
    # call expressions, and nothing else nests: this splitter sees method
    # signatures, never string literals, so quote handling stays off.
    #
    # `Nest::Paren | Nest::Angle` with `per_kind: false` is the whole of the
    # old body's depth model — one counter incremented by `<` and `(` alike
    # and decremented by `>` and `)`, with `[]` and `{}` inert. Those are two
    # orthogonal choices in `Rules` (`nest` picks which characters count,
    # `per_kind` picks how many counters exist), which is why this reads as a
    # plain preset despite earlier surveys in this series calling the
    # combination inexpressible.
    SPLIT_COMMAS_RULES = Noir::TopLevelSplit::Rules.new(
      nest: Noir::TopLevelSplit::Nest::Paren | Noir::TopLevelSplit::Nest::Angle,
      quotes: "",
      escape: Noir::TopLevelSplit::Escape::None,
      strip: false,
      empties: Noir::TopLevelSplit::Empties::Keep,
      per_kind: false,
      clamp: true,
    )

    private def split_top_level_commas(text : String) : Array(String)
      Noir::TopLevelSplit.split(text, ',', SPLIT_COMMAS_RULES)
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

    private def extract_braced_block(text : String, start : Int32) : Tuple(String, Int32)?
      chars = text.chars
      i = start
      while i < chars.size && chars[i] != '{'
        i += 1
      end
      return if i >= chars.size

      body_start = i + 1
      depth = 1
      i += 1
      in_string = false
      string_quote = '\0'

      while i < chars.size && depth > 0
        c = chars[i]
        if in_string
          if c == '\\' && i + 1 < chars.size
            i += 2
            next
          end
          in_string = false if c == string_quote
          i += 1
          next
        end

        case c
        when '"', '\''
          in_string = true
          string_quote = c
        when '{'
          depth += 1
        when '}'
          depth -= 1
          break if depth == 0
        else
          # ignore
        end
        i += 1
      end

      return if depth != 0
      {chars[body_start...i].join, body_start}
    end

    private def strip_dart_comments(text : String) : String
      result = String::Builder.new
      i = 0
      chars = text.chars
      in_string = false
      string_quote = '\0'

      while i < chars.size
        c = chars[i]

        if in_string
          if c == '\\' && i + 1 < chars.size
            result << c
            result << chars[i + 1]
            i += 2
            next
          elsif c == string_quote
            in_string = false
          end
          result << c
          i += 1
          next
        end

        if c == '"' || c == '\''
          in_string = true
          string_quote = c
          result << c
          i += 1
          next
        end

        if i + 1 < chars.size && c == '/' && chars[i + 1] == '/'
          result << ' '
          result << ' '
          i += 2
          while i < chars.size && chars[i] != '\n'
            result << ' '
            i += 1
          end
          if i < chars.size
            result << chars[i]
            i += 1
          end
          next
        end

        if i + 1 < chars.size && c == '/' && chars[i + 1] == '*'
          result << ' '
          result << ' '
          i += 2
          # Scan to EOF; the old `i + 1 < chars.size` bound left the final char
          # of an UNTERMINATED block comment un-blanked (leaked as live code).
          while i < chars.size && !(chars[i] == '*' && i + 1 < chars.size && chars[i + 1] == '/')
            result << (chars[i] == '\n' ? '\n' : ' ')
            i += 1
          end
          if i + 1 < chars.size
            result << ' '
            result << ' '
            i += 2
          end
          next
        end

        result << c
        i += 1
      end

      result.to_s
    end
  end
end
