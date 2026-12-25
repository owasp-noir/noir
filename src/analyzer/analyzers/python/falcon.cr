require "../../engines/python_engine"
require "../../../miniparsers/python_request_fields"

module Analyzer::Python
  class Falcon < PythonEngine
    analyzer_for "python_falcon"

    # Reference: https://falcon.readthedocs.io/en/stable/user/tutorial.html
    #
    # Falcon is a class-based REST framework. Routes are registered with
    # `app.add_route('/path', ResourceInstance())` where the resource class
    # defines responder methods named `on_get`, `on_post`, `on_put`,
    # `on_delete`, `on_patch`, `on_head`, `on_options`. A `suffix=` keyword
    # allows a single class to serve multiple routes via e.g. `on_get_item`.
    #
    # Parameter access inside a responder:
    #   req.get_param("key") / req.params["key"]   → query
    #   req.get_header("X-Key")                    → header
    #   req.cookies["name"] / req.get_cookie_values(…) → cookie
    #   req.media / await req.get_media()          → json (body)
    #   req.bounded_stream                         → form (raw body stream)

    RESPONDER_METHODS = {
      "on_get"     => "GET",
      "on_post"    => "POST",
      "on_put"     => "PUT",
      "on_delete"  => "DELETE",
      "on_patch"   => "PATCH",
      "on_head"    => "HEAD",
      "on_options" => "OPTIONS",
    }

    ATTRIBUTES = {"params" => "query", "cookies" => "cookie", "media" => "json"}
    GETTERS    = {"get_param" => "query", "get_header" => "header", "get_cookie_values" => "cookie"}

    def analyze
      parallel_python_sources do |path, current_base_path|
        @logger.debug "Analyzing #{path}"
        analyze_file(path, current_base_path)
      end

      result
    end

    private def analyze_file(path : ::String, definition_base_path : ::String)
      source = read_file_content(path)
      return unless source.includes?("falcon")
      lines = source.lines
      syntax = Noir::PythonSourceIndex.parse(source)
      classes = syntax.classes.to_h { |klass| {klass.name, klass.row} }
      resource_instances = {} of ::String => ::String
      syntax.calls.each { |call| call.binding.try { |name| resource_instances[name] = call.callee } }
      import_map = find_imported_modules(definition_base_path, path, source)
      source_cache = Hash(::String, ::String).new
      source_cache[path] = source
      class_cache = Hash(::String, Hash(::String, Int32)).new

      syntax.calls.each do |call|
        next if call.receiver.empty?
        if call.name == "add_static_route"
          static_path = call.argument(0, "prefix").try(&.literal) || next
          details = Details.new(PathInfo.new(path, call.row + 1))
          result << Endpoint.new(static_route_path(static_path), "GET", details)
          next
        end
        next unless call.name == "add_route"
        path_arg = call.argument(0, "uri_template") || call.argument(0, "path") || next
        route_path = path_arg.literal || next
        resource = call.argument(1, "resource") || next
        resource_ref = resource.reference || next
        suffix = call.args.find(&.keyword.==("suffix")).try(&.literal)
        resource_ref = resource_instances[resource_ref]? || resource_ref
        resolved_class = resolve_resource_class(
          resource_ref,
          path,
          source,
          lines,
          classes,
          import_map,
          source_cache,
          class_cache
        )
        next if resolved_class.nil?

        class_path, class_source, class_lines, class_line = resolved_class

        emit_endpoints_for_class(
          route_file_path: path,
          class_file_path: class_path,
          lines: class_lines,
          class_line: class_line,
          route_path: route_path,
          route_line: call.row,
          suffix: suffix.presence,
          definition_base_path: definition_base_path,
          source: class_source
        )
      end
    end

    private def emit_endpoints_for_class(*,
                                         route_file_path : ::String,
                                         class_file_path : ::String,
                                         lines : Array(::String),
                                         class_line : Int32,
                                         route_path : ::String,
                                         route_line : Int32,
                                         suffix : ::String?,
                                         definition_base_path : ::String,
                                         source : ::String)
      python_syntax(lines).methods_by_scope[class_line]?.try &.each do |function|
        http_method = resolve_responder(function.name, suffix) || next
        codeblock = lines[function.row..function.end_row].join('\n')
        params = extract_request_params(codeblock, http_method)
        params.concat(Noir::URLPath.params(route_path, Noir::URLPath::BRACE_WITH_CONSTRAINT))
        details = Details.new(PathInfo.new(route_file_path, route_line + 1))
        endpoint = Endpoint.new(Noir::URLPath.normalize(route_path, Noir::URLPath::BRACE_TYPED_ASCII, rooted: false), http_method, params, details)
        push_callees_from(endpoint, codeblock, function.row, class_file_path, definition_base_path: definition_base_path, source: source)
        result << endpoint
      end
    end

    # Matches a responder method name against an optional `suffix=` filter.
    # Without a suffix, only bare `on_get` / `on_post` / … are accepted.
    # With suffix `item`, only `on_get_item` / `on_post_item` / … match.
    private def resolve_responder(method_name : ::String, suffix : ::String?) : ::String?
      RESPONDER_METHODS.each do |responder, http_method|
        if suffix.nil? || suffix.empty?
          return http_method if method_name == responder
        else
          return http_method if method_name == "#{responder}_#{suffix}"
        end
      end
      nil
    end

    private def resolve_resource_class(resource_ref : ::String,
                                       current_path : ::String,
                                       current_source : ::String,
                                       current_lines : Array(::String),
                                       current_classes : Hash(::String, Int32),
                                       import_map : Hash(::String, Tuple(::String, Int32)),
                                       source_cache : Hash(::String, ::String),
                                       class_cache : Hash(::String, Hash(::String, Int32))) : Tuple(::String, ::String, Array(::String), Int32)?
      parts = resource_ref.split(".")
      return if parts.empty?

      if parts.size == 1
        class_name = parts[0]
        if class_line = current_classes[class_name]?
          return {current_path, current_source, current_lines, class_line}
        end

        if imported = import_map[class_name]?
          return resolve_class_in_file(imported[0], class_name, source_cache, class_cache)
        end

        return
      end

      import_name = parts[0]
      class_name = parts[-1]
      return unless imported = import_map[import_name]?

      resolve_class_in_file(imported[0], class_name, source_cache, class_cache)
    end

    private def resolve_class_in_file(file_path : ::String,
                                      class_name : ::String,
                                      source_cache : Hash(::String, ::String),
                                      class_cache : Hash(::String, Hash(::String, Int32))) : Tuple(::String, ::String, Array(::String), Int32)?
      return if file_path.empty? || !File.exists?(file_path)

      source = source_cache[file_path] ||= read_file_content(file_path)
      lines = source.lines
      classes = class_cache[file_path] ||= python_syntax(lines).classes.to_h { |klass| {klass.name, klass.row} }
      return unless class_line = classes[class_name]?

      {file_path, source, lines, class_line}
    end

    private def static_route_path(route_path : ::String) : ::String
      normalized = Noir::URLPath.normalize(route_path, Noir::URLPath::BRACE_TYPED_ASCII, rooted: false)
      normalized = "/#{normalized}" unless normalized.starts_with?("/")
      normalized = normalized.gsub(/\/+/, "/")
      normalized = normalized[0...-1] if normalized.ends_with?("/") && normalized != "/"
      normalized == "/" ? "/*" : "#{normalized}/*"
    end

    private def extract_request_params(body : ::String, http_method : ::String) : Array(Param)
      syntax = Noir::PythonSourceIndex.parse(body)
      getters = GETTERS.dup
      syntax.calls.each { |call| getters[call.name] = "query" if call.name.starts_with?("get_param_as_") }
      fields = Noir::PythonRequestFields.extract(syntax, "req", ATTRIBUTES, getters)
      if http_method.in?("GET", "HEAD", "OPTIONS")
        fields.reject! { |_, type| type == "json" }
      else
        attributes = syntax.attributes.select(&.receiver.==("req")).map(&.name)
        fields << {"body", "form"} if attributes.includes?("bounded_stream")
        if attributes.includes?("get_media")
          fields.concat(Noir::TreeSitterPythonRouteExtractor.extract_request_params(body, "req", direct_json_method: "get_media").select { |_, type| type == "json" })
        end
        if (attributes.includes?("media") || attributes.includes?("get_media")) && fields.none? { |_, type| type == "json" }
          fields << {"body", "json"}
        end
      end
      fields.uniq.map { |name, type| Param.new(name, "", type) }
    end
  end
end
