require "../../../miniparsers/aiohttp_app_graph"
require "../../../miniparsers/python_request_fields"
require "../../engines/python_engine"
require "./python_helper"

module Analyzer::Python
  class Aiohttp < PythonEngine
    analyzer_for "python_aiohttp"

    # Reference: https://docs.aiohttp.org/en/stable/web_quickstart.html
    #
    # aiohttp supports two route registration styles:
    #
    #   1. Imperative: `app.router.add_get("/path", handler)`,
    #      `app.router.add_route("GET", "/path", handler)`, etc.
    #
    #   2. RouteTableDef decorators: `@routes.get("/path")`.
    #
    # Handlers receive a `request` object with attributes for reading
    # inputs:
    #   request.match_info["name"] / .get("name")            → path
    #   request.rel_url.query["x"] / request.query["x"]      → query
    #   request.headers["X-Foo"] / .get("X-Foo")             → header
    #   request.cookies["sid"] / .get("sid")                 → cookie
    #   await request.json()  (optionally assigned to a var) → json
    #   await request.post()  (optionally assigned to a var) → form
    #
    # Path parameters use `{name}` in the route string and are recorded
    # as `path` params, matching Bottle / FastAPI conventions.

    HTTP_METHOD_NAMES         = %w[get post put delete patch head options]
    AIOHTTP_SOURCE_MARKERS_RE = Regex.union(
      ["aiohttp", "RouteTableDef", "web.", ".add_route", ".add_static", ".add_view"] +
      HTTP_METHOD_NAMES.map { |method| ".add_#{method}" }
    )

    COMPETING_FRAMEWORKS = %w[sanic fastapi litestar starlette quart robyn ninja bottle falcon flask]

    private def aiohttp_relevant_source?(source : ::String) : Bool
      return false unless content_matches?(source, AIOHTTP_SOURCE_MARKERS_RE)
      syntax = Noir::PythonSourceIndex.parse(source)
      return true unless syntax.imports.any? { |item| COMPETING_FRAMEWORKS.includes?(item.target.partition('.').first) }
      syntax.imports.any? do |item|
        item.target.in?("aiohttp.web", "aiohttp.RouteTableDef") || item.target.starts_with?("aiohttp.web.") || item.target.starts_with?("aiohttp.web_")
      end || syntax.attributes.any? { |attr| attr.receiver == "aiohttp" && attr.name == "web" }
    end

    def analyze
      graph = app_graph
      each_python_source do |path, base|
        source = read_file_content(path)
        next unless source.includes?("HomeAssistantView") || aiohttp_relevant_source?(source)
        syntax = Noir::PythonSourceIndex.parse(source)
        lines = source.lines
        if source.includes?("HomeAssistantView")
          emit_home_assistant_views(path, lines, source, base)
          next unless aiohttp_relevant_source?(source)
        end
        imports = find_imported_modules(base, path, source)
        handlers = {} of ::String => Int32
        syntax.functions.each { |function| handlers[function.name] ||= function.row }
        prefixes = collect_app_prefixes(syntax)
        aliases = {} of ::String => ::String
        syntax.assignments.each do |assignment|
          if assignment.kind == "attribute" && assignment.value.ends_with?(".add_route")
            aliases[assignment.name] = assignment.value.rpartition('.').first
          end
        end
        web = Set{"web", "aiohttp.web"}
        syntax.imports.each { |item| web << item.name if item.target == "aiohttp.web" }
        syntax.calls.each do |call|
          receiver = aliases[call.callee]?
          verb = receiver ? "route" : call.name.lchop("add_")
          next unless HTTP_METHOD_NAMES.includes?(verb) || verb.in?("route", "view", "static")
          if receiver || (call.name.starts_with?("add_") && !call.receiver.empty?) || call.definition_row
            owner = receiver || call.receiver
            target = receiver ? call.callee : owner
          elsif web.includes?(call.receiver)
            parent = call.parent.try { |i| syntax.calls[i] }
            site = parent if parent && parent.name == "add_routes"
            owner = (target = site.try(&.receiver)) || call.container.to_s
          else
            next
          end
          pos = verb == "route" ? 1 : 0
          route = call.argument(pos, verb == "static" ? "prefix" : "path").try(&.literal) || next
          (graph.try(&.prefixes(path, site || call, target, normalize_receiver(owner))) || prefixes_for_receiver(owner, prefixes)).each do |prefix|
            url = Helper.normalized_join(prefix, route)
            if verb == "static"
              result << Endpoint.new(static_route_path(url), "GET", Details.new(PathInfo.new(path, call.row + 1)))
              next
            end
            handler = call.argument(pos + 1, "handler").try(&.reference)
            if verb == "view"
              name = call.definition_row.try { |row| syntax.class_rows[row]?.try(&.name) } || handler.try(&.split(".").last) || next
              emit_class_view_endpoints(path, lines, url, call.row, name, definition_base_path: base, source: source)
              next
            end
            method = verb == "route" ? call.argument(0, "method").try(&.literal) : verb
            next unless method
            expand_aiohttp_methods(method).each do |expanded|
              if row = call.definition_row || handler.try { |name| handlers[name.split(".").last]? }
                emit_endpoint(path, lines, row, url, expanded, call.row, definition_base_path: base, source: source)
              elsif handler && !emit_external_handler_endpoint(path, url, expanded, call.row, handler, imports, definition_base_path: base)
                endpoint = Endpoint.new(url, expanded, Details.new(PathInfo.new(path, call.row + 1)))
                Noir::URLPath.add_params(endpoint, url, Noir::URLPath::BRACE_WORD_CONSTRAINT)
                result << endpoint
              end
            end
          end
        end
      end
      result
    end

    # The mounts of the whole scan. A module that only imports aiohttp code may pass its apps on.
    private def app_graph : Noir::AiohttpAppGraph?
      return unless python_source_files.any? { |path| read_file_content(path).includes?(".add_subapp") }
      symbols = {} of ::String => Hash(::String, Tuple(::String, ::String))
      spelled = python_source_files.to_h { |path| {Noir::PathScope.expand(path), path} }
      each_python_source do |path, base|
        found = [File.dirname(path), python_project_root(path), base].flat_map { |root| Noir::ImportGraph::Python.find_imported_symbols(root, path, read_file_content(path)).to_a }
        named = found.map { |name, target| {name, {spelled[Noir::PathScope.expand(target[0])]? || target[0], target[1]}} }.group_by(&.first)
        # Two roots may both hold a module of that name.
        symbols[path] = named.reject { |_, items| items.map(&.last.first).uniq!.count { |file| !file.ends_with?("__init__.py") } > 1 }.transform_values(&.last.last)
      end
      sources = {} of ::String => Noir::AiohttpAppGraph::Source
      found = symbols.keys.select { |path| read_file_content(path).includes?(".add_subapp") || aiohttp_relevant_source?(read_file_content(path)) }
      until found.empty?
        found.each do |path|
          syntax = Noir::PythonSourceIndex.parse(read_file_content(path))
          sources[path] = Noir::AiohttpAppGraph::Source.new(syntax, Noir::PythonNameUses.new(read_file_content(path)), symbols[path], collect_app_prefixes(syntax))
        end
        found = symbols.keys.select { |path| !sources.has_key?(path) && symbols[path].each_value.any? { |target| sources.has_key?(target.first) } }
      end
      Noir::AiohttpAppGraph.new(sources) { |prefixes, edges| propagate_mount_prefixes(prefixes, edges) { |parent, mount| parent == Noir::AiohttpAppGraph::UNKNOWN ? parent : Helper.normalized_join(parent, mount) } }
    end

    # Both named route collections and sub-apps inherit their parent's prefixes.
    private def collect_app_prefixes(syntax : Noir::PythonSourceIndex) : Hash(::String, Array(::String))
      prefixes = Hash(::String, Array(::String)).new
      mounts = [] of Tuple(::String, ::String, ::String)
      syntax.calls.each do |call|
        case call.name
        when "add_subapp"
          prefix = call.argument(0, "prefix").try(&.literal) || next
          child = call.argument(1, "subapp").try(&.reference) || next
        when "add_routes"
          prefix = ""
          child = call.argument(0, "routes").try(&.reference) || next
        else
          next
        end
        mounts << {normalize_receiver(call.receiver), prefix, normalize_receiver(child)}
      end
      mounts.each { |_, _, child| prefixes[child] = [] of ::String }
      mounts.each { |parent, _, _| prefixes[parent] ||= [""] }
      propagate_mount_prefixes(prefixes, mounts) { |parent_prefix, mount_prefix| Helper.normalized_join(parent_prefix, mount_prefix) }
      prefixes.each_value { |list| list << "" if list.empty? }
      prefixes
    end

    private def expand_aiohttp_methods(method : ::String) : Array(::String)
      normalized = method.upcase
      return HTTP_METHOD_NAMES.map(&.upcase) if normalized == "*"

      [normalized]
    end

    private def emit_class_view_endpoints(path : ::String,
                                          lines : Array(::String),
                                          route_path : ::String,
                                          report_line : Int32,
                                          class_name : ::String,
                                          *,
                                          definition_base_path : ::String,
                                          source : ::String)
      class_index = Noir::PythonSourceIndex.parse(source).classes.find(&.name.==(class_name)).try(&.row)
      if class_index.nil?
        details = Details.new(PathInfo.new(path, report_line + 1))
        endpoint = Endpoint.new(route_path, "GET", details)
        Noir::URLPath.add_params(endpoint, route_path, Noir::URLPath::BRACE_WORD_CONSTRAINT)
        result << endpoint
        return
      end

      method_defs = find_class_http_method_defs(Noir::PythonSourceIndex.parse(source), class_index)
      method_defs.each do |method, method_index|
        body = extract_function_body(lines, method_index)
        request_params = extract_request_params(body, method, "self.request", constants: request_key_lookup(path, source))
        emit_endpoint_with_params_and_callees(
          path,
          route_path,
          method,
          report_line,
          method_index + 1,
          body,
          request_params,
          definition_base_path: definition_base_path,
          source: source,
          handler: handler_at(lines, method_index, path)
        )
      end
    end

    private def emit_endpoint(path : ::String,
                              lines : Array(::String),
                              def_index : Int32,
                              route_path : ::String,
                              method : ::String,
                              report_line : Int32,
                              *,
                              definition_base_path : ::String,
                              source : ::String)
      function_body = extract_function_body(lines, def_index)
      request_params = extract_request_params(function_body, method, constants: request_key_lookup(path, source))

      emit_endpoint_with_params_and_callees(
        path,
        route_path,
        method,
        report_line,
        def_index + 1,
        function_body,
        request_params,
        definition_base_path: definition_base_path,
        source: source,
        handler: handler_at(lines, def_index, path)
      )
    end

    private def emit_endpoint_with_params_and_callees(path : ::String,
                                                      route_path : ::String,
                                                      method : ::String,
                                                      report_line : Int32,
                                                      body_start_line : Int32,
                                                      function_body : ::String,
                                                      request_params : Array(Param),
                                                      *,
                                                      definition_base_path : ::String,
                                                      source : ::String,
                                                      handler_path : ::String? = nil,
                                                      handler : Handler? = nil)
      seen = Set(::String).new
      all_params = [] of Param

      route_path.scan(/\{(\w+)(?::[^}]+)?\}/) do |match|
        key = "path:#{match[1]}"
        all_params << Param.new(match[1], "", "path") if seen.add?(key)
      end

      request_params.each do |p|
        key = "#{p.param_type}:#{p.name}"
        all_params << p if seen.add?(key)
      end

      details = Details.new(PathInfo.new(path, report_line + 1))
      endpoint = Endpoint.new(route_path, method, details)
      endpoint.protocol = "ws" if websocket_response_body?(function_body)
      endpoint.handler = handler
      all_params.each { |p| endpoint.push_param(p) }

      push_callees_from(
        endpoint,
        function_body,
        body_start_line,
        handler_path || path,
        definition_base_path: definition_base_path,
        source: source
      )

      result << endpoint
    end

    private def emit_external_handler_endpoint(path : ::String,
                                               route_path : ::String,
                                               method : ::String,
                                               report_line : Int32,
                                               handler_name : ::String,
                                               import_modules : Hash(::String, Tuple(::String, Int32)),
                                               *,
                                               definition_base_path : ::String) : Bool
      resolved = resolve_external_handler(handler_name, path, import_modules)
      return false unless resolved

      handler_path, function_name = resolved
      return false unless File.exists?(handler_path)

      handler_source = read_file_content(handler_path)
      handler_lines = handler_source.lines
      def_index = Noir::PythonSourceIndex.parse(handler_source).functions.find(&.name.==(function_name)).try(&.row)
      return false unless def_index

      function_body = extract_function_body(handler_lines, def_index)
      request_params = extract_request_params(function_body, method, constants: request_key_lookup(handler_path, handler_source))
      emit_endpoint_with_params_and_callees(
        path,
        route_path,
        method,
        report_line,
        def_index + 1,
        function_body,
        request_params,
        definition_base_path: definition_base_path,
        source: handler_source,
        handler_path: handler_path,
        handler: handler_at(handler_lines, def_index, handler_path)
      )

      true
    end

    private def websocket_response_body?(body : ::String) : Bool
      Noir::PythonSourceIndex.parse(body).calls.any?(&.name.==("WebSocketResponse"))
    end

    private def ha_string_constant(path : ::String, source : ::String, base_path : ::String, name : ::String) : ::String?
      if value = constant_value(source, name)
        return value.literal
      end
      imported = find_imported_modules(base_path, path, source)[name]? || return
      constant_value(read_file_content(imported[0]), name).try(&.literal)
    end

    private def constant_value(source : ::String, name : ::String)
      matches = Noir::PythonSourceIndex.parse(source).assignments.select { |assignment| assignment.scope.nil? && assignment.name == name }
      matches.first if matches.size == 1
    end

    HA_BODY_CHECK = /(?m)^.*(?:\braise\s+[A-Za-z_]|\bis_admin\b|\bHTTPStatus\.(?:UNAUTHORIZED|FORBIDDEN)\b|\b40[13]\b).*$/

    private def ha_view_access(setting : ::String?, lines : Array(::String), method_index : Int32, body : ::String) : Array(Access::Clause)
      source = "HomeAssistantView requires_auth"
      signed_in = Access::Atom.new(:authenticated)
      clauses = [setting ? Access::Clause.new([signed_in, Access::Atom.new(:unresolved, setting)], source) : Access::Clause.new([signed_in], source)]
      idx = method_index - 1
      open = 0
      while idx >= 0
        line = lines[idx].strip
        idx -= 1
        open += line.count(")]}") - line.count("([{")
        next if open > 0
        break unless line.starts_with?('@')
        clauses << Access::Clause.unresolved(line, line)
      end
      body.scan(HA_BODY_CHECK) { |m| clauses << Access::Clause.unresolved(m[0].strip, m[0].strip) }
      clauses
    end

    # `name` assigned the literal `True` once at module level in `source`.
    private def emit_home_assistant_views(path : ::String, lines : Array(::String), source : ::String,
                                          base_path : ::String) : Nil
      syntax = Noir::PythonSourceIndex.parse(source)
      fields = syntax.assignments.group_by(&.scope)
      syntax.classes.each do |klass|
        next unless klass.bases.any? { |base| base.split(".").last == "HomeAssistantView" }
        urls = [] of ::String
        requires_auth = true
        auth_setting = nil
        fields[klass.row]?.try &.each do |field|
          case field.name
          when "url"
            url = field.literal || ha_string_constant(path, source, base_path, field.value)
            urls.unshift(url) if url
          when "extra_urls"
            field.strings.try { |values| urls.concat(values) }
          when "requires_auth"
            requires_auth = field.value != "False"
            unless field.value == "True" || constant_value(source, field.value).try(&.value) == "True"
              auth_setting = "requires_auth = #{field.value}"
            end
          end
        end
        class_index = klass.row
        next if urls.empty?

        find_class_http_method_defs(Noir::PythonSourceIndex.parse(source), class_index).each do |method, method_index|
          body = extract_function_body(lines, method_index)
          request_params = extract_request_params(body, method, "request", constants: request_key_lookup(path, source))
          urls.uniq.each do |url|
            emit_endpoint_with_params_and_callees(path, url, method, method_index, method_index + 1, body, request_params,
              definition_base_path: base_path, source: source, handler: handler_at(lines, method_index, path))
            next unless requires_auth
            endpoint = result.pop
            endpoint.add_tag(Tag.new("auth", "Protected by HomeAssistantView requires_auth", "python_aiohttp",
              requires: ha_view_access(auth_setting, lines, method_index, body)))
            result << endpoint
          end
        end
      end
    end

    private def find_class_http_method_defs(syntax : Noir::PythonSourceIndex, row : Int32)
      methods = syntax.methods_by_scope[row]? || [] of Noir::PythonSourceIndex::Declaration
      methods.compact_map { |function| {function.name.upcase, function.row} if HTTP_METHOD_NAMES.includes?(function.name) }
    end

    private def prefixes_for_receiver(receiver : ::String,
                                      app_prefixes : Hash(::String, Array(::String))) : Array(::String)
      app_prefixes[normalize_receiver(receiver)]? || [""]
    end

    private def normalize_receiver(receiver : ::String) : ::String
      normalized = receiver.strip
      normalized = normalized[0...-7] if normalized.ends_with?(".router")
      normalized.split(".").last
    end

    private def static_route_path(path : ::String) : ::String
      normalized = Helper.normalize_path(path)
      normalized = normalized[0...-1] if normalized.ends_with?("/") && normalized != "/"
      normalized == "/" ? "/*" : "#{normalized}/*"
    end

    REQUEST_TYPES = {"match_info" => "path", "query" => "query", "headers" => "header", "cookies" => "cookie",
                     "json()" => "json", "post()" => "form", "rel_url.query" => "query"}

    @request_key_lookups = Hash(::String, Noir::PythonRequestKeys::Lookup).new

    # A handler uses its defining module. Build exports only when a computed
    # key needs them, and share the lookup across that module's handlers.
    private def request_key_lookup(path : ::String, source : ::String) : Noir::PythonRequestKeys::Lookup
      @request_key_lookups[path] ||= begin
        values = nil.as(Hash(::String, ::String)?)
        Noir::PythonRequestKeys::Lookup.new do |name|
          exports = values
          unless exports
            exports = Noir::PythonSourceIndex.parse(source).request_key_strings
            values = exports
          end
          exports[name]?
        end
      end
    end

    private def extract_request_params(body : ::String, method : ::String, request_expr : ::String = "request", *, constants : Noir::PythonRequestKeys::Globals? = nil) : Array(Param)
      return [] of Param unless body.includes?(request_expr)
      syntax = Noir::PythonSourceIndex.parse(body)
      params = Noir::PythonRequestFields.extract(syntax, request_expr, REQUEST_TYPES, constants: constants)
      {"json" => "json", "post" => "form"}.each do |name, type|
        next unless syntax.calls.any? { |call| call.receiver == request_expr && call.name == name }
        next if syntax.assignments.any? { |assignment| assignment.receiver == "#{request_expr}.#{name}()" }
        params << {"body", type} unless params.any? { |_, kind| kind == type }
      end
      params.uniq.map { |key, type| Param.new(key, "", type) }
    end
  end
end
