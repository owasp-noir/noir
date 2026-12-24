require "../../engines/python_engine"
require "../../../miniparsers/tornado_routes"

module Analyzer::Python
  class Tornado < PythonEngine
    analyzer_for "python_tornado"

    # What a route keeps as a path param for the regex-route test: a named
    # or unnamed capture group (Tornado hands either to the handler), an
    # optional non-capturing group around one, and a trailing `/?`. A group
    # of alternatives (`(robots\.txt|favicon\.ico)`) is left, so it alone
    # marks the route as a regex.
    PARAM_GROUP_RE          = /\((?:\?P<\w+>)?(?!\?)[^()|]*\)/
    OPTIONAL_GROUP_RE       = /\(\?:[^()|]*\)\??/
    TRAILING_OPTIONAL_SLASH = /\/\?\z/

    @file_content_cache = Hash(::String, ::String).new
    @file_lines_cache = Hash(::String, Array(::String)).new
    @class_line_cache = Hash(::String, Hash(::String, Int32)).new
    @import_modules_cache = Hash(::String, Hash(::String, Tuple(::String, Int32))).new
    @pattern_consts_cache = Hash(::String, Hash(::String, ::String)).new

    def analyze
      endpoints = [] of Endpoint
      python_source_files.each do |path|
        source = memoized_file_content(path)
        tornado_free = !source.includes?("tornado")
        next unless source.includes?('[') || source.includes?("Application")
        seen = Set(Tuple(::String, ::String)).new
        Noir::TornadoRoutes.extract(source).each do |entry|
          next if tornado_free && !tornado_module_handler?(path, entry.handler)
          pattern = expand_route_pattern(path, entry.prefix, entry.pattern, entry.format)
          next unless seen.add?({pattern, entry.handler})
          route = Noir::URLPath.strip_regex_anchors(pattern)
          regex = Noir::URLPath.regex_route?(route.gsub(PARAM_GROUP_RE, "{x}").gsub(OPTIONAL_GROUP_RE, "{x}").sub(TRAILING_OPTIONAL_SLASH, "/"))
          extract_endpoints_from_handler(path, route, entry.handler).each do |endpoint|
            endpoint.details = Details.new(PathInfo.new(path, entry.row + 1))
            endpoint.kind = "regex" if regex
            endpoints << endpoint
          end
        end
      end
      endpoints
    end

    private def expand_route_pattern(file_path : ::String, prefix : ::String, literal : ::String, format_arg : ::String?) : ::String
      route = literal
      if prefix.downcase.includes?('f')
        route = route.gsub(/\{([A-Za-z_]\w*)\}/) { |field, m| pattern_const(file_path, m[1]) || field }
      end
      if format_arg
        names = format_arg.strip.lchop('(').rchop(')').split(',').map(&.strip).reject(&.empty?)
        slot = -1
        route = route.gsub("%s") do |placeholder|
          slot += 1
          next placeholder unless name = names[slot]?
          pattern_const(file_path, name) || "{#{name.split('.').last.lchop('_')}}"
        end
      end
      route
    end

    private def pattern_const(file_path : ::String, name : ::String) : ::String?
      if value = pattern_consts(file_path)[name]?
        return value
      end
      imported = resolve_imports(file_path)[name]? || return
      pattern_consts(imported[0])[name]?
    end

    private def pattern_consts(file_path : ::String) : Hash(::String, ::String)
      @pattern_consts_cache[file_path] ||= begin
        Noir::TreeSitterPythonRouteExtractor.module_string_constants(memoized_file_content(file_path))
      end
    end

    # Whether `handler_class`, as referenced in `file_path`, is imported
    # from a module that mentions `tornado`.
    private def tornado_module_handler?(file_path : ::String, handler_class : ::String) : Bool
      import_map = resolve_imports(file_path)
      parts = handler_class.split(".")
      candidates = [handler_class, parts[0...-1].join("."), parts.first]
      candidates.any? do |name|
        (info = import_map[name]?) && !info[0].empty? && memoized_file_content(info[0]).includes?("tornado")
      end
    end

    private def extract_endpoints_from_handler(file_path : ::String, route_path : ::String, handler_class : ::String) : Array(Endpoint)
      endpoints = [] of Endpoint

      # First try to find the handler class in the application file
      found = extract_endpoints_from_class_in_file(file_path, route_path, handler_class, endpoints)

      # If not found locally, resolve imports
      unless found
        import_map = resolve_imports(file_path)
        if import_map.has_key?(handler_class)
          resolved_path, _ = import_map[handler_class]
          if File.exists?(resolved_path)
            extract_endpoints_from_class_in_file(resolved_path, route_path, handler_class, endpoints)
          end
        elsif handler_class.includes?(".")
          parts = handler_class.split(".")
          class_name = parts.last
          module_parts = parts[0...-1]
          resolved = false

          # Try full module path first (e.g., "foo.bar" for foo.bar.Handler)
          module_name = module_parts.join(".")
          if import_map.has_key?(module_name)
            resolved_path, _ = import_map[module_name]
            if File.exists?(resolved_path)
              resolved = extract_endpoints_from_class_in_file(resolved_path, route_path, class_name, endpoints)
            end
          end

          # Fall back to individual module parts (e.g., "handlers" for handlers.ApiHandler)
          unless resolved
            module_parts.each do |name|
              if import_map.has_key?(name)
                resolved_path, _ = import_map[name]
                if File.exists?(resolved_path)
                  if extract_endpoints_from_class_in_file(resolved_path, route_path, class_name, endpoints)
                    break
                  end
                end
              end
            end
          end
        end
      end

      # Only fall back to default GET if handler was not found anywhere
      if endpoints.empty?
        endpoint = Endpoint.new(route_path, "GET")
        endpoints << endpoint
      end

      endpoints
    end

    private def extract_endpoints_from_class_in_file(file_path : ::String, route_path : ::String, handler_class : ::String, endpoints : Array(Endpoint)) : Bool
      lines = @file_lines_cache[file_path] ||= memoized_file_content(file_path).lines
      syntax = python_syntax(lines)
      classes = @class_line_cache[file_path] ||= syntax.classes.to_h { |klass| {klass.name, klass.row} }
      row = classes[handler_class]? || return false
      websocket = syntax.class_rows[row].bases.any?(&.ends_with?("WebSocketHandler"))
      syntax.methods_by_scope[row]?.try &.each do |function|
        ws = websocket && function.name == "open"
        next unless ws || HTTP_CLASS_VIEW_METHODS.includes?(function.name)
        params = captures(function, route_path)
        request_params(function.body).each { |param| add_unique_param(params, param) }
        endpoint = Endpoint.new(route_path, ws ? "GET" : function.name.upcase, params)
        endpoint.protocol = "ws" if ws
        endpoint.handler = handler_at(lines, function.row, file_path)
        push_callees_from(endpoint, function.body, function.body_row, file_path,
          definition_base_path: base_path_for(file_path), source: memoized_file_content(file_path))
        endpoints << endpoint
      end
      true
    end

    private def captures(function : Noir::PythonSourceIndex::Declaration, route_path : ::String) : Array(Param)
      params = [] of Param

      route_path.scan(/\{([a-zA-Z_][a-zA-Z0-9_]*)\}/) do |match|
        add_unique_param(params, Param.new(match[1], "", "path"))
      end

      route_path.scan(/\(\?P<([a-zA-Z_][a-zA-Z0-9_]*)>/) do |match|
        add_unique_param(params, Param.new(match[1], "", "path"))
      end
      return params unless params.empty?

      capture_count = unnamed_regex_capture_count(route_path)
      return params if capture_count == 0

      names = function.params.map(&.name.lstrip('*')).reject(&.in?("self", "cls", "args", "kwargs"))
      names.first(capture_count).each do |name|
        add_unique_param(params, Param.new(name, "", "path"))
      end

      params
    end

    private def unnamed_regex_capture_count(route_path : ::String) : Int32
      count = 0
      route_path.scan(/(?:^|[^\\])\((?!\?)/) do
        count += 1
      end
      count
    end

    private def add_unique_param(params : Array(Param), param : Param)
      return if params.any? { |existing| existing.name == param.name && existing.param_type == param.param_type }
      params << param
    end

    private def resolve_imports(file_path : ::String) : Hash(::String, Tuple(::String, Int32))
      @import_modules_cache[file_path] ||= begin
        content = memoized_file_content(file_path)
        find_imported_modules(base_path_for(file_path), file_path, content)
      end
    end

    # Pick the base path that owns this file so the engine's definition
    # resolver can locate imported modules relative to the right root.
    private def base_path_for(file_path : ::String) : ::String
      python_base_path_for(file_path)
    end

    # Cache repeated handler reads across analysis passes, including when the locator cache
    # has exhausted its budget. Delegate file access to `Analyzer#read_file_content`.
    private def memoized_file_content(file_path : ::String) : ::String
      return @file_content_cache[file_path] if @file_content_cache.has_key?(file_path)
      content = begin
        read_file_content(file_path)
      rescue e : IO::Error
        @logger.debug "Failed to read file: #{file_path} (#{e.message})"
        ""
      end
      @file_content_cache[file_path] = content
      content
    end

    private def request_params(body : ::String) : Array(Param)
      syntax = Noir::PythonSourceIndex.parse(body)
      params = [] of Param
      syntax.calls.each do |call|
        if call.name.in?("json_decode", "loads") && call.args.any?(&.value.==("self.request.body"))
          params << Param.new("body", "", "json")
          next
        end
        next unless call.receiver == "self"
        type = case call.name
               when "get_argument", "get_arguments", "get_query_argument", "get_query_arguments" then "query"
               when "get_body_argument", "get_body_arguments"                                    then "form"
               when "get_cookie", "get_secure_cookie", "get_signed_cookie"                       then "cookie"
               else                                                                                   next
               end
        key = call.argument(0, "name").try(&.literal) || next
        params << Param.new(key, "", type)
      end
      syntax.reads.each do |read|
        params << Param.new(read.key, "", "header") if read.receiver == "self.request.headers"
      end
      params
    end
  end
end
