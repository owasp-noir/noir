require "../../../models/analyzer"
require "../../engines/java_engine"
require "../../../miniparsers/jvm_lambda_dsl_extractor_ts"
require "../../../miniparsers/java_parameter_extractor_ts"
require "../../../miniparsers/kotlin_parameter_extractor_ts"
require "../../../miniparsers/kotlin_route_extractor_ts"
require "../../../utils/jvm_literal"
require "../../../utils/url_path"

module Analyzer::Java
  # Javalin runs on the lambda-DSL routing style:
  # `app.get("/x", ctx -> ...)` and `path("/api", () -> { ... })`
  # nested via `app.routes(() -> { ... })`. The shared
  # `TreeSitterJvmLambdaDslExtractor` does the heavy lifting; this
  # analyzer just supplies the Javalin method-name set and turns
  # the raw scan results into `Endpoint`s.
  class Javalin < Analyzer
    analyzer_for "java_javalin"

    include JavaEngine

    JAVALIN_MARKERS = ["io.javalin"]

    # Javalin's request-context helpers. `header` and `cookie`
    # double as response setters, but using them with a single
    # string argument is overwhelmingly the read path — false
    # positives here are cheap (a benign extra param to scan).
    CONFIG = Noir::TreeSitterJvmLambdaDslExtractor::Config.new(
      verb_methods: {
        "get"     => "GET",
        "post"    => "POST",
        "put"     => "PUT",
        "delete"  => "DELETE",
        "patch"   => "PATCH",
        "head"    => "HEAD",
        "options" => "OPTIONS",
        "query"   => "QUERY",
        "sse"     => "GET",
      },
      nest_methods: Set{"path"},
      handler_methods: Set{"addHandler", "addHttpHandler"},
      crud_methods: Set{"crud"},
      transparent_methods: Set{"routes", "before", "after"},
      query_methods: Set{"queryParam", "queryParamAsClass", "queryParams"},
      form_methods: Set{"formParam", "formParamAsClass", "formParams", "uploadedFile", "uploadedFiles"},
      header_methods: Set{"header", "headerAsClass"},
      cookie_methods: Set{"cookie"},
      body_methods: Set{"body", "bodyAsBytes", "bodyAsInputStream", "bodyInputStream"},
      body_typed_methods: Set{"bodyAsClass", "bodyValidator", "bodyStreamAsClass"},
      websocket_methods: Set{"ws"},
    )

    def analyze
      include_callee = callees_needed?
      java_dto_builder = Noir::TreeSitterJavaDtoIndex.new
      kotlin_dto_builder = Noir::TreeSitterKotlinDtoIndex.new
      file_list = all_files()
      file_list.each do |path|
        next unless jvm_source?(path)
        kotlin = path.ends_with?(".kt")
        next if JavaEngine.test_path?(base_relative_path(path))
        next unless File.exists?(path)

        content = read_file_content(path)
        next unless JAVALIN_MARKERS.any? { |m| content.includes?(m) }

        constants = string_constants_for(content, kotlin)
        # The config scans below are textual, so they read a comment-free
        # copy (offsets kept): a `// note` after `contextPath = "/api"`
        # would otherwise end up in the value, and a commented-out
        # `staticFiles.add(...)` would be a static mount.
        config_source = kotlin ? Noir::KotlinSourceMask.code_only(content) : JavaEngine.strip_comments(content)
        context_path = context_path_for(config_source, constants, kotlin)
        routes = if kotlin
                   Noir::TreeSitterKotlinRouteExtractor.extract_lambda_dsl_routes(content, CONFIG, constants, include_callees: include_callee)
                 else
                   Noir::TreeSitterJvmLambdaDslExtractor.extract_routes(content, CONFIG, include_callees: include_callee)
                 end
        java_dto_index : Noir::TreeSitterJavaDtoIndex::Index? = nil
        kotlin_dto_index : Noir::TreeSitterKotlinDtoIndex::Index? = nil
        if routes.any? { |route| route.body_type.try { |body_type| !body_type.blank? } }
          if kotlin
            kotlin_dto_index = kotlin_dto_builder.build_for(path, content)
          else
            java_dto_index = java_dto_builder.build_for(path, content)
          end
        end
        routes.each do |route|
          @result << build_endpoint(route, path, context_path, java_dto_index, kotlin_dto_index)
        end

        collect_static_file_endpoints(config_source, constants, kotlin).each do |entry|
          endpoint_path, line = entry
          @result << Endpoint.new(Noir::URLPath.join_trimmed(context_path, endpoint_path), "GET", Details.new(PathInfo.new(path, line)))
        end
      end

      Fiber.yield
      @result
    end

    private def build_endpoint(route : Noir::TreeSitterJvmLambdaDslExtractor::Route,
                               path : String,
                               context_path : String,
                               java_dto_index : Noir::TreeSitterJavaDtoIndex::Index?,
                               kotlin_dto_index : Noir::TreeSitterKotlinDtoIndex::Index?) : Endpoint
      params = [] of Param
      route.query_params.each { |name| params << Param.new(name, "", "query") }
      route.form_params.each { |name| params << Param.new(name, "", "form") }
      route.header_params.each { |name| params << Param.new(name, "", "header") }
      route.cookie_params.each { |name| params << Param.new(name, "", "cookie") }
      emit_body_params(route, java_dto_index, kotlin_dto_index, params) if route.has_body?

      details = Details.new(PathInfo.new(path, route.line + 1))
      endpoint = Endpoint.new(Noir::URLPath.join_trimmed(context_path, route.path), route.verb, params, details)
      endpoint.protocol = route.protocol

      # 1-hop callees out of the handler lambda body. The Route
      # extractor doesn't carry the file path, so attach it here.
      route.callees.each do |entry|
        name, line = entry
        endpoint.push_callee(Callee.new(name, path: path, line: line))
      end

      endpoint
    end

    private def emit_body_params(route : Noir::TreeSitterJvmLambdaDslExtractor::Route,
                                 java_dto_index : Noir::TreeSitterJavaDtoIndex::Index?,
                                 kotlin_dto_index : Noir::TreeSitterKotlinDtoIndex::Index?,
                                 sink : Array(Param))
      if body_type = route.body_type
        unless body_type.empty?
          return if emit_java_dto_params(body_type, java_dto_index, sink)
          return if emit_kotlin_dto_params(body_type, kotlin_dto_index, sink)
        end
      end

      unless route.body_params.empty?
        route.body_params.each { |name| sink << Param.new(name, "", "json") }
        return
      end

      sink << Param.new("body", route.body_type || "", "json")
    end

    private def emit_java_dto_params(body_type : String,
                                     dto_index : Noir::TreeSitterJavaDtoIndex::Index?,
                                     sink : Array(Param)) : Bool
      return false unless dto_index
      fields = dto_index[body_type]? || dto_index[body_type.rpartition('.').last]?
      return false unless fields

      emitted = false
      fields.each do |field|
        next if field.json_ignored?
        sink << Param.new(field.json_name, Noir::JvmLiteral.value_of(field.init_value), "json")
        emitted = true
      end
      emitted
    end

    private def emit_kotlin_dto_params(body_type : String,
                                       dto_index : Noir::TreeSitterKotlinDtoIndex::Index?,
                                       sink : Array(Param)) : Bool
      return false unless dto_index
      fields = dto_index[body_type]? || dto_index[body_type.rpartition('.').last]?
      return false unless fields

      emitted = false
      fields.each do |field|
        next if field.server_managed? || field.json_ignored?
        sink << Param.new(field.json_name, field.literal_default, "json")
        emitted = true
      end
      emitted
    end

    private def collect_static_file_endpoints(content : String,
                                              constants : Hash(String, String),
                                              kotlin : Bool) : Array(Tuple(String, Int32))
      endpoints = [] of Tuple(String, Int32)
      collect_static_file_add_endpoints(content, constants, endpoints, kotlin)
      collect_webjar_endpoints(content, endpoints)
      endpoints.uniq
    end

    private def collect_static_file_add_endpoints(content : String,
                                                  constants : Hash(String, String),
                                                  endpoints : Array(Tuple(String, Int32)),
                                                  kotlin : Bool)
      offset = 0
      while marker = next_static_files_add_marker(content, offset)
        offset = marker + 3
        # Kotlin also configures it with a trailing lambda:
        # `staticFiles.add { it.hostedPath = "/assets" }`.
        open_idx = content.index(kotlin ? /[({]/ : '(', marker)
        next unless open_idx
        close_idx = if content[open_idx] == '{'
                      JavaEngine.find_matching_delimiter(content, open_idx, '{', '}')
                    else
                      JavaEngine.find_matching_paren(content, open_idx)
                    end
        next unless close_idx

        args = content[(open_idx + 1)...close_idx]
        line = line_number_for_index(content, marker)
        if hosted_path = hosted_path_from_static_file_config(args, constants, kotlin)
          endpoints << {static_mount_path(hosted_path), line}
        elsif directory_add_call?(args)
          endpoints << {"/**", line}
        end
      end
    end

    private def collect_webjar_endpoints(content : String,
                                         endpoints : Array(Tuple(String, Int32)))
      offset = 0
      while marker = content.index("enableWeb", offset)
        offset = marker + 9
        next unless enable_webjars_call?(content, marker)
        endpoints << {"/webjars/**", line_number_for_index(content, marker)}
      end
    end

    private def next_static_files_add_marker(content : String, offset : Int32) : Int32?
      static_files_marker = content.index(".staticFiles.add", offset)
      add_static_marker = content.index(".addStaticFiles", offset)
      markers = [static_files_marker, add_static_marker].compact
      markers.min?
    end

    # Kotlin statements end at the newline, Java ones at the `;`.
    JAVA_HOSTED_PATH_RE    = /\.hostedPath\s*=\s*([^;]+);/
    KOTLIN_HOSTED_PATH_RE  = /\.hostedPath\s*=\s*([^;\n]+)/
    JAVA_CONTEXT_PATH_RE   = /(?:router|routing)\.contextPath\s*=\s*([^;]+);/
    KOTLIN_CONTEXT_PATH_RE = /(?:router|routing)\.contextPath\s*=\s*([^;\n]+)/

    private def hosted_path_from_static_file_config(args : String,
                                                    constants : Hash(String, String),
                                                    kotlin : Bool) : String?
      args.scan(kotlin ? KOTLIN_HOSTED_PATH_RE : JAVA_HOSTED_PATH_RE) do |match|
        if hosted_path = resolve_string_expression(match[1], constants)
          return hosted_path
        end
      end
      nil
    end

    private def directory_add_call?(args : String) : Bool
      first_arg = first_argument(args).strip
      first_arg.starts_with?('"') || !!(first_arg =~ /\A[A-Za-z_][A-Za-z0-9_.]*\z/)
    end

    private def static_mount_path(hosted_path : String) : String
      normalized = normalize_optional_path(hosted_path)
      normalized.empty? ? "/**" : Noir::URLPath.join_trimmed(normalized, "**")
    end

    private def context_path_for(content : String, constants : Hash(String, String), kotlin : Bool) : String
      content.scan(kotlin ? KOTLIN_CONTEXT_PATH_RE : JAVA_CONTEXT_PATH_RE) do |match|
        if context_path = resolve_string_expression(match[1], constants)
          return normalize_optional_path(context_path)
        end
      end

      content.scan(/\.contextPath\s*\(([^)]*)\)/) do |match|
        if context_path = resolve_string_expression(match[1], constants)
          return normalize_optional_path(context_path)
        end
      end

      ""
    end

    private def string_constants_for(content : String, kotlin : Bool) : Hash(String, String)
      if kotlin
        return Noir::TreeSitterKotlinRouteExtractor.expand_constant_interpolations(
          Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(content))
      end

      constants = Hash(String, String).new
      Noir::TreeSitter.parse_java(content) do |root|
        constants = Noir::TreeSitterJavaRouteExtractor.extract_string_constants_from(root, content)
      end
      constants
    end

    private def resolve_string_expression(expression : String,
                                          constants : Hash(String, String)) : String?
      parts = expression.split('+').map(&.strip).reject(&.empty?)
      return if parts.empty?

      values = parts.compact_map do |part|
        resolve_string_part(part, constants)
      end

      values.size == parts.size ? values.join : nil
    end

    private def resolve_string_part(part : String, constants : Hash(String, String)) : String?
      if part.starts_with?('"') && part.ends_with?('"') && part.size >= 2
        return part[1..-2]
      end

      if resolved = constants[part]?
        return resolved
      end

      suffix = ".#{part}"
      matches = constants.compact_map do |key, value|
        key.ends_with?(suffix) ? value : nil
      end.uniq!
      matches.size == 1 ? matches.first : nil
    end

    private def enable_webjars_call?(content : String, marker : Int32) : Bool
      # marker is a CHAR index; use char-based slicing (byte_slice would misread
      # the prefix when a multi-byte char precedes the call). `content[start, n]`
      # clamps at end-of-string instead of raising.
      match =
        if content[marker, 13] == "enableWebjars"
          "enableWebjars"
        elsif content[marker, 13] == "enableWebJars"
          "enableWebJars"
        else
          return false
        end

      after_idx = marker + match.size
      while after_idx < content.size && content[after_idx].ascii_whitespace?
        after_idx += 1
      end
      after_idx < content.size && content[after_idx] == '('
    end
  end
end
