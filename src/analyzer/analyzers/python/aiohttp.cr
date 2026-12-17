require "../../../miniparsers/python_route_extractor"
require "../../../miniparsers/python_route_extractor_ts"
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
    #   2. RouteTableDef decorators: `@routes.get("/path")`,
    #      `@routes.route("GET", "/path")`, etc. (shape is the same as
    #      Flask/Sanic and handled by PythonRouteExtractor.)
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

    HTTP_METHOD_NAMES = %w[get post put delete patch head options]

    # The route-discovery patterns below interpolate only the
    # PYTHON_VAR_NAME_REGEX/DOT_NATION constants and this fixed method
    # alternation, so the inline literals were recompiling identical
    # PCRE2 patterns on every source line of every file (and rebuilding
    # `methods_re` with a `join` each line). Compile once here; the
    # `.to_s` expansion of the interpolated constants is byte-identical
    # to the previous inline form, so matching behaviour is unchanged.
    METHODS_ALT = HTTP_METHOD_NAMES.join("|")

    ROUTE_DECO_RE       = /@(#{PYTHON_VAR_NAME_REGEX})\.route\([rf]?['"]([A-Za-z*]+)['"]\s*,\s*[rf]?['"]([^'"]*)['"]/
    ADD_METHOD_RE       = /(#{DOT_NATION})\.add_(#{METHODS_ALT})\([rf]?['"]([^'"]*)['"]\s*,\s*(?:handler\s*=\s*)?(#{DOT_NATION})/
    ADD_STATIC_RE       = /(#{DOT_NATION})\.add_static\([rf]?['"]([^'"]*)['"]/
    ADD_ROUTE_RE        = /(#{DOT_NATION})\.add_route\([rf]?['"]([A-Za-z*]+)['"]\s*,\s*[rf]?['"]([^'"]*)['"]\s*,\s*(?:handler\s*=\s*)?(#{DOT_NATION})/
    ADD_ROUTE_ALIAS_RE  = /^(#{PYTHON_VAR_NAME_REGEX})\([rf]?['"]([A-Za-z*]+)['"]\s*,\s*[rf]?['"]([^'"]*)['"]\s*,\s*(?:handler\s*=\s*)?(#{DOT_NATION})/
    ROUTE_ALIAS_RE      = /^(#{PYTHON_VAR_NAME_REGEX})=(#{DOT_NATION})\.add_route/
    ADD_VIEW_RE         = /(#{DOT_NATION})\.add_view\([rf]?['"]([^'"]*)['"]\s*,\s*(?:handler\s*=\s*)?(#{DOT_NATION})/
    WEB_METHOD_GUARD_RE = /\bweb\.(?:#{METHODS_ALT})\s*\(/
    WEB_METHOD_RE       = /\bweb\.(#{METHODS_ALT})\s*\(\s*[rf]?['"]([^'"]*)['"]\s*,\s*(?:handler\s*=\s*)?(#{DOT_NATION})/
    WEB_VIEW_RE         = /\bweb\.view\s*\(\s*[rf]?['"]([^'"]*)['"]\s*,\s*(?:handler\s*=\s*)?(#{DOT_NATION})/
    # Method-first `web.route("METHOD", "/path", handler)` — the only way to
    # reach a route whose verb has no dedicated `web.<method>()` shorthand
    # (e.g. `QUERY`, RFC 10008). Same free-form method capture as
    # ROUTE_DECO_RE/ADD_ROUTE_RE, so any verb works, not just QUERY.
    WEB_ROUTE_RE   = /\bweb\.route\s*\(\s*[rf]?['"]([A-Za-z*]+)['"]\s*,\s*[rf]?['"]([^'"]*)['"]\s*,\s*(?:handler\s*=\s*)?(#{DOT_NATION})/
    HANDLER_DEF_RE = /^\s*(?:async\s+)?def\s+([a-zA-Z_][a-zA-Z0-9_]*)\s*\(/
    DEF_METHOD_RE  = /^\s*(?:async\s+)?def\s+(#{METHODS_ALT})\s*\(/

    # Spaces are stripped before the `add_<method>` match, so the route
    # path is re-extracted from the original (spaced) line. Precompile one
    # matcher per method name so the re-extraction isn't a per-route PCRE2
    # compile. Keyed by the same names captured by ADD_METHOD_RE.
    ADD_METHOD_ORIG_RE = HTTP_METHOD_NAMES.to_h do |m|
      {m, /\.add_#{m}\s*\(\s*[rf]?['"]([^'"]*)['"]/}
    end

    # Prefix-collection matchers. `collect_app_prefixes` /
    # `collect_route_list_ranges` scan every line of every file, so these
    # were per-line PCRE2 recompiles before hoisting.
    APP_PREFIX_RE      = /^(#{PYTHON_VAR_NAME_REGEX})(?::#{PYTHON_VAR_NAME_REGEX})?=(?:web\.)?Application\(/
    ADD_SUBAPP_RE      = /(#{DOT_NATION})\.add_subapp\s*\(\s*[rf]?['"]([^'"]*)['"]\s*,\s*(#{DOT_NATION})/
    ADD_ROUTES_VAR_RE  = /(#{DOT_NATION})\.add_routes\s*\(\s*(#{PYTHON_VAR_NAME_REGEX})/
    ADD_ROUTES_CALL_RE = /(#{DOT_NATION})\.add_routes\s*\(/
    LIST_ASSIGN_RE     = /^\s*(#{PYTHON_VAR_NAME_REGEX})\s*=\s*\[/

    # `extract_request_params` runs once per endpoint and builds ~12
    # regexes from the handler's request-var name (`request` /
    # `self.request`). The var name is dynamic so the patterns can't be
    # class constants, but there are only a handful of distinct names per
    # app — memoize the compiled set per request_expr so 30k endpoints
    # don't each pay a PCRE2 JIT compile.
    private record RequestParamRegexes,
      match_info_bracket : Regex,
      match_info_get : Regex,
      query_bracket : Regex,
      query_get : Regex,
      json_assign : Regex,
      json_await : Regex,
      post_assign : Regex,
      post_await : Regex,
      dict : Array(Tuple(::String, ::String, Regex, Regex))

    @request_param_regex_cache = Hash(::String, RequestParamRegexes).new
    @alias_route_origin_regex_cache = Hash(::String, Regex).new

    private def alias_route_origin_regex(alias_name : ::String) : Regex
      @alias_route_origin_regex_cache[alias_name] ||= /^\s*#{Regex.escape(alias_name)}\s*\(\s*[rf]?['"][A-Za-z*]+['"]\s*,\s*[rf]?['"]([^'"]*)['"]/
    end

    # Method-first `@<router>.route("GET", "/path")` original-line
    # matcher (recovers spaces the space-stripped line lost). The router
    # name is discovered per decorator line, but real files reuse the
    # same router variable (e.g. `routes`) across every such decorator,
    # so memoize per name instead of rebuilding it on every match.
    @route_deco_origin_regex_cache = Hash(::String, Regex).new

    private def route_deco_origin_regex(router_name : ::String) : Regex
      @route_deco_origin_regex_cache[router_name] ||= /@#{router_name}\s*\.\s*route\s*\(\s*[rf]?['"][A-Za-z*]+['"]\s*,\s*[rf]?['"]([^'"]*)['"]/
    end

    # `<var>["key"]` / `<var>.get("key")` access patterns for variables
    # bound to `await request.json()` / `await request.post()`. The
    # variable name is discovered (dynamic but low-cardinality), so the
    # compiled pair is memoized per name instead of being rebuilt per
    # handler body.
    @body_var_access_regex_cache = Hash(::String, Tuple(Regex, Regex)).new

    private def body_var_access_regexes(var : ::String) : Tuple(Regex, Regex)
      @body_var_access_regex_cache[var] ||= {
        /[^a-zA-Z_]#{Regex.escape(var)}\s*\[\s*['"]([^'"]+)['"]\s*\]/,
        /[^a-zA-Z_]#{Regex.escape(var)}\.get\s*\(\s*['"]([^'"]+)['"]/,
      }
    end

    def analyze
      handler_routes = Hash(::String, Array(Tuple(::String, ::String, Int32, ::String))).new
      # path => [{route_path, http_method, line_index, handler_name}]
      class_view_routes = Hash(::String, Array(Tuple(::String, Int32, ::String))).new
      # path => [{route_path, line_index, class_name}]

      python_files = python_source_files
      base_paths.each do |current_base_path|
        python_files.each do |path|
          next unless path_under_root?(path, current_base_path)
          @logger.debug "Analyzing #{path}"

          # Prefer the detector-cached content over a fresh disk read;
          # falls back to File.read (same encoding: utf-8, invalid: :skip)
          # when the file wasn't cached.
          file_content = read_file_content(path)
          lines = file_content.lines
          if file_content.includes?("HomeAssistantView")
            emit_home_assistant_views(path, lines, file_content, current_base_path)
          end
          next unless aiohttp_relevant_source?(file_content)

          import_modules = find_imported_modules(current_base_path, path, file_content)
          app_prefixes = collect_app_prefixes(lines)
          route_table_prefixes = collect_route_table_prefixes(lines, app_prefixes)
          route_list_prefixes = collect_route_list_prefixes(lines, app_prefixes)
          route_aliases = Hash(::String, ::String).new

          handler_routes[path] ||= [] of Tuple(::String, ::String, Int32, ::String)
          class_view_routes[path] ||= [] of Tuple(::String, Int32, ::String)

          # Tree-sitter pre-pass for Style B decorators. aiohttp's
          # `@routes.route("METHOD", "/path")` has a method-first signature
          # that the generic extractor would misread as path="METHOD", so
          # we skip any decoration whose attribute is literally `route`
          # and fall back to a dedicated regex below for that shape only.
          view_attributes = {"view" => "GET"}
          Noir::TreeSitterPythonRouteExtractor.extract_decorations(file_content, extra_attributes: view_attributes).each do |deco|
            next if deco.attribute_name == "route"
            prefixes = route_table_prefixes[deco.router_name]? || [""]
            if deco.attribute_name == "view"
              prefixes.each do |prefix|
                class_view_routes[path] << {Helper.normalized_join(prefix, deco.path), deco.decorator_line, deco.def_name}
              end
              next
            end

            prefixes.each do |prefix|
              deco.methods.uniq.each do |deco_method|
                def_line = deco.def_line >= 0 ? deco.def_line : deco.decorator_line
                next if def_line == deco.decorator_line
                emit_endpoint(
                  path,
                  lines,
                  def_line,
                  Helper.normalized_join(prefix, deco.path),
                  deco_method,
                  deco.decorator_line,
                  definition_base_path: current_base_path,
                  source: file_content
                )
              end
            end
          end

          handler_definitions = {} of ::String => Int32
          lines.each_with_index do |source_line, line_index|
            line = source_line.includes?('#') ? strip_python_comment(source_line) : source_line
            if line.includes?("def ") && (definition = line.match(HANDLER_DEF_RE))
              handler_definitions[definition[1]] ||= line_index
            end
            stripped = line.gsub(" ", "")

            # Style B (continued): the method-first `@<router>.route("GET", "/path")`
            # shape kept as regex because tree-sitter's generic route
            # decoder assumes path-first.
            aiohttp_route_deco = stripped.includes?(".route(") ? stripped.match(ROUTE_DECO_RE) : nil
            if aiohttp_route_deco
              method = aiohttp_route_deco[2].upcase
              route_path = aiohttp_route_deco[3]
              if orig_match = line.match(route_deco_origin_regex(aiohttp_route_deco[1]))
                route_path = orig_match[1]
              end
              expand_aiohttp_methods(method).each do |expanded_method|
                process_decorator_route(
                  path,
                  lines,
                  line_index,
                  route_path,
                  expanded_method,
                  definition_base_path: current_base_path,
                  source: file_content
                )
              end
            end

            # Style A: app.router.add_<method>("/path", handler)
            add_match = stripped.includes?(".add_") ? stripped.match(ADD_METHOD_RE) : nil
            if add_match
              receiver = add_match[1]
              method_name = add_match[2]
              route_path = add_match[3]
              handler_name = add_match[4]
              if (orig_re = ADD_METHOD_ORIG_RE[method_name]?) && (orig_match = line.match(orig_re))
                route_path = orig_match[1]
              end
              prefixes_for_receiver(receiver, app_prefixes).each do |prefix|
                handler_routes[path] << {Helper.normalized_join(prefix, route_path), method_name.upcase, line_index, handler_name}
              end
            end

            # Static file route:
            #   app.router.add_static("/static/", path="...")
            # aiohttp serves all files below the mounted prefix, so expose
            # it as a GET wildcard endpoint. Respect sub-app prefixes via
            # the same receiver prefix table as imperative routes.
            static_match = stripped.includes?(".add_static(") ? stripped.match(ADD_STATIC_RE) : nil
            if static_match
              receiver = static_match[1]
              static_path = static_match[2]
              if orig_match = line.match(/\.add_static\s*\(\s*[rf]?['"]([^'"]*)['"]/)
                static_path = orig_match[1]
              end
              prefixes_for_receiver(receiver, app_prefixes).each do |prefix|
                full_path = static_route_path(Helper.normalized_join(prefix, static_path))
                result << Endpoint.new(full_path, "GET", Details.new(PathInfo.new(path, line_index + 1)))
              end
            end

            # Style A: app.router.add_route("METHOD", "/path", handler)
            if stripped.includes?(".add_route") && (alias_match = stripped.match(ROUTE_ALIAS_RE))
              route_aliases[alias_match[1]] = alias_match[2]
            end

            add_route_match = stripped.includes?(".add_route(") ? stripped.match(ADD_ROUTE_RE) : nil
            if add_route_match
              receiver = add_route_match[1]
              method = add_route_match[2].upcase
              route_path = add_route_match[3]
              handler_name = add_route_match[4]
              if orig_match = line.match(/\.add_route\s*\(\s*[rf]?['"][A-Za-z*]+['"]\s*,\s*[rf]?['"]([^'"]*)['"]/)
                route_path = orig_match[1]
              end
              prefixes_for_receiver(receiver, app_prefixes).each do |prefix|
                expand_aiohttp_methods(method).each do |expanded_method|
                  handler_routes[path] << {Helper.normalized_join(prefix, route_path), expanded_method, line_index, handler_name}
                end
              end
            end

            # Style A alias:
            #   add_route = app.router.add_route
            #   add_route("GET", "/path", handler)
            alias_route_match = stripped.includes?("(") ? stripped.match(ADD_ROUTE_ALIAS_RE) : nil
            if alias_route_match && (receiver = route_aliases[alias_route_match[1]]?)
              method = alias_route_match[2].upcase
              route_path = alias_route_match[3]
              handler_name = alias_route_match[4]
              if orig_match = line.match(alias_route_origin_regex(alias_route_match[1]))
                route_path = orig_match[1]
              end
              prefixes_for_receiver(receiver, app_prefixes).each do |prefix|
                expand_aiohttp_methods(method).each do |expanded_method|
                  handler_routes[path] << {Helper.normalized_join(prefix, route_path), expanded_method, line_index, handler_name}
                end
              end
            end

            # Style D: class-based views via
            # `app.router.add_view("/path", ViewClass)`.
            add_view_match = stripped.includes?(".add_view(") ? stripped.match(ADD_VIEW_RE) : nil
            if add_view_match
              receiver = add_view_match[1]
              route_path = add_view_match[2]
              class_name = add_view_match[3].split(".").last
              if orig_match = line.match(/\.add_view\s*\(\s*[rf]?['"]([^'"]*)['"]/)
                route_path = orig_match[1]
              end
              prefixes_for_receiver(receiver, app_prefixes).each do |prefix|
                class_view_routes[path] << {Helper.normalized_join(prefix, route_path), line_index, class_name}
              end
            end

            # Style C: `web.<method>("/path", handler)` route entries that
            # live inside `app.add_routes([...])` lists or in a
            # standalone `routes = [...]` literal passed to
            # `app.add_routes(routes)`. The list itself doesn't need
            # tracking — every `web.<method>(...)` call only exists as a
            # route declaration in real aiohttp code. Multi-line entries
            # are coalesced by `join_until_python_call_closes` so the
            # path/handler regex sees the full call.
            if stripped.includes?("web.") && stripped.matches?(WEB_METHOD_GUARD_RE)
              effective_line = python_paren_delta(line) > 0 ? join_until_python_call_closes(lines, line_index, line) : line
              effective_line.scan(WEB_METHOD_RE) do |web_match|
                next if web_match.size < 4
                method_name = web_match[1]
                route_path = web_match[2]
                handler_name = web_match[3]
                prefixes_for_add_routes_call(effective_line, app_prefixes, route_list_prefixes, line_index).each do |prefix|
                  handler_routes[path] << {Helper.normalized_join(prefix, route_path), method_name.upcase, line_index, handler_name}
                end
              end
            end

            # Style C (method-first): `web.route("METHOD", "/path", handler)`
            # entries, resolved through the same list/receiver prefix logic
            # as the Style C block above. Guarded separately from
            # WEB_METHOD_GUARD_RE since `route` isn't one of the METHODS_ALT
            # shorthand names (see WEB_ROUTE_RE for why this shape exists).
            if stripped.includes?("web.route(")
              effective_line = python_paren_delta(line) > 0 ? join_until_python_call_closes(lines, line_index, line) : line
              effective_line.scan(WEB_ROUTE_RE) do |web_route_match|
                next if web_route_match.size < 4
                route_method = web_route_match[1]
                route_path = web_route_match[2]
                handler_name = web_route_match[3]
                prefixes_for_add_routes_call(effective_line, app_prefixes, route_list_prefixes, line_index).each do |prefix|
                  expand_aiohttp_methods(route_method).each do |expanded_method|
                    handler_routes[path] << {Helper.normalized_join(prefix, route_path), expanded_method, line_index, handler_name}
                  end
                end
              end
            end

            # Style D: class-based views via `web.view("/path", ViewClass)`.
            # aiohttp dispatches to async `get` / `post` / ... methods on
            # the class, so emit one endpoint per method definition.
            if stripped.includes?("web.view(")
              effective_line = python_paren_delta(line) > 0 ? join_until_python_call_closes(lines, line_index, line) : line
              effective_line.scan(WEB_VIEW_RE) do |view_match|
                next if view_match.size < 3
                route_path = view_match[1]
                class_name = view_match[2].split(".").last
                prefixes_for_add_routes_call(effective_line, app_prefixes, route_list_prefixes, line_index).each do |prefix|
                  class_view_routes[path] << {Helper.normalized_join(prefix, route_path), line_index, class_name}
                end
              end
            end
          end

          # Resolve add_X handler references by finding their def lines.
          handler_routes[path].each do |route_path, method, line_index, handler_name|
            def_index = handler_definitions[handler_name.split(".").last]?
            if def_index.nil?
              if emit_external_handler_endpoint(
                   path,
                   route_path,
                   method,
                   line_index,
                   handler_name,
                   import_modules,
                   definition_base_path: current_base_path
                 )
                next
              end

              # Handler is defined in another module (common with
              # `app.add_routes([web.get("/x", handler_from_other_file)])`).
              # Emit the endpoint anyway with path params parsed from
              # the route literal; the body-side param extraction is
              # skipped because there's no local def to walk.
              details = Details.new(PathInfo.new(path, line_index + 1))
              endpoint = Endpoint.new(route_path, method, details)
              Noir::URLPath.add_params(endpoint, route_path, Noir::URLPath::BRACE_WORD_CONSTRAINT)
              result << endpoint
              next
            end
            emit_endpoint(
              path,
              lines,
              def_index,
              route_path,
              method,
              line_index,
              definition_base_path: current_base_path,
              source: file_content
            )
          end

          # Resolve class-based `web.view(...)` registrations by finding
          # HTTP verb methods on the referenced `web.View` subclass.
          class_view_routes[path].each do |route_path, line_index, class_name|
            emit_class_view_endpoints(
              path,
              lines,
              route_path,
              line_index,
              class_name,
              definition_base_path: current_base_path,
              source: file_content
            )
          end
        end
      end

      result
    end

    # Frameworks whose registration syntax overlaps aiohttp's enough to trip
    # the loose markers below — sanic's `@app.get("/x")` and its
    # `app.add_route(handler, "/x")` in particular. A file that imports one of
    # them and has no aiohttp server import is theirs. Mirrors the same guard
    # in the Flask analyzer.
    COMPETING_FRAMEWORK_IMPORT_RE =
      /^\s*(?:from|import)\s+(?:sanic|fastapi|litestar|starlette|quart|robyn|ninja|bottle|falcon|flask)\b/m

    # The server half of aiohttp (`aiohttp.web`, `from aiohttp import web`),
    # not the client (`ClientSession`) that FastAPI and Sanic apps pull in for
    # outbound requests. `aiohttp.web` anywhere covers `import aiohttp.web`,
    # `from aiohttp.web import ...` and `aiohttp.web.Application()` after a
    # plain `import aiohttp`.
    AIOHTTP_WEB_MODULE_RE = /\baiohttp\.web/

    # `from aiohttp import <names>`: capture 1 is a parenthesised list (it can
    # span lines and carry `# comments`, `)` included), capture 2 a plain list
    # (a trailing comment is not part of it, a backslash continues it).
    AIOHTTP_FROM_IMPORT_RE =
      /^[ \t]*from[ \t]+aiohttp[ \t]+import[ \t]*(?:\(((?:[^)#]++|#[^\n]*+)*+)\)|((?:[^\n#\\]++|\\\r?\n)*+))/m
    AIOHTTP_SERVER_NAME_RE = /\b(?:web(?:_\w+)?|RouteTableDef)\b/
    IMPORT_LIST_COMMENT_RE = /#[^\n]*/

    private def aiohttp_server_import?(source : ::String) : Bool
      return true if source.matches?(AIOHTTP_WEB_MODULE_RE)

      source.scan(AIOHTTP_FROM_IMPORT_RE) do |import|
        names = (import[1]? || import[2]? || "").gsub(IMPORT_LIST_COMMENT_RE, "")
        return true if names.matches?(AIOHTTP_SERVER_NAME_RE)
      end
      false
    end

    private def aiohttp_relevant_source?(source : ::String) : Bool
      return false if source.matches?(COMPETING_FRAMEWORK_IMPORT_RE) && !aiohttp_server_import?(source)

      source.includes?("aiohttp") ||
        source.includes?("RouteTableDef") ||
        source.includes?("web.") ||
        HTTP_METHOD_NAMES.any? { |method| source.includes?(".add_#{method}(") } ||
        # The trailing `(` matters. Without it this also fired on Django
        # Ninja's `api.add_router("/events/", …)`, which contains `.add_route`
        # as a substring — that let the whole aiohttp pass loose on a
        # django-ninja module and read its `@api.get(…)` decorators as aiohttp
        # routes.
        source.includes?(".add_route(") ||
        source.includes?(".add_routes(") ||
        source.includes?(".add_static(") ||
        source.includes?(".add_view(")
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
      class_index = find_class_def(lines, class_name)
      if class_index.nil?
        details = Details.new(PathInfo.new(path, report_line + 1))
        endpoint = Endpoint.new(route_path, "GET", details)
        Noir::URLPath.add_params(endpoint, route_path, Noir::URLPath::BRACE_WORD_CONSTRAINT)
        result << endpoint
        return
      end

      method_defs = find_class_http_method_defs(lines, class_index)
      method_defs.each do |method, method_index|
        body = extract_function_body(lines, method_index)
        request_params = extract_request_params(body, method, "self.request")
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

    private def process_decorator_route(path : ::String,
                                        lines : Array(::String),
                                        line_index : Int32,
                                        route_path : ::String,
                                        method : ::String,
                                        *,
                                        definition_base_path : ::String,
                                        source : ::String)
      def_index = Noir::PythonRouteExtractor.find_def_line(lines, line_index)
      return if def_index == line_index
      emit_endpoint(
        path,
        lines,
        def_index,
        route_path,
        method,
        line_index,
        definition_base_path: definition_base_path,
        source: source
      )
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
      request_params = extract_request_params(function_body, method)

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
      def_index = find_handler_def(handler_lines, function_name)
      return false unless def_index

      function_body = extract_function_body(handler_lines, def_index)
      request_params = extract_request_params(function_body, method)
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

    private def websocket_response_body?(function_body : ::String) : Bool
      function_body.includes?("WebSocketResponse")
    end

    # Home Assistant's `HomeAssistantView.register` adds each verb method of
    # a view at its `url` and `extra_urls` with `router.add_route`.
    # `requires_auth` defaults to True on the base.
    HA_VIEW_CLASS_RE   = /^(\s*)class\s+([A-Za-z_]\w*)\s*\(([^)]*\bHomeAssistantView\b[^)]*)\)\s*:/
    HA_VIEW_URL_RE     = /^url\s*(?::[^=]+)?=\s*(?:[rf]?['"]([^'"]+)['"]|([A-Z_][A-Z0-9_]*)\s*$)/
    HA_VIEW_EXTRA_RE   = /^extra_urls\s*(?::[^=]+)?=\s*\[([^\]]*)\]/
    HA_VIEW_NO_AUTH_RE = /^requires_auth\s*(?::[^=]+)?=\s*False\b/
    HA_VIEW_AUTH_RE    = /^requires_auth\s*(?::[^=]+)?=\s*([^#]+?)\s*(?:#.*)?$/
    HA_VIEW_STRINGS_RE = /[rf]?['"]([^'"]+)['"]/

    # `URL_API_STATES = "/api/states"`: a module-level string constant in
    # `source` or the module it is imported from (`homeassistant.const`).
    private def ha_string_constant(path : ::String, source : ::String, base_path : ::String, name : ::String) : ::String?
      const_re = /^#{Regex.escape(name)}\s*(?::[^=\n]+)?=\s*[rf]?['"]([^'"\n]+)['"]/m
      if m = source.match(const_re)
        return m[1]
      end
      imported = find_imported_modules(base_path, path, source)[name]? || return
      read_file_content(imported[0]).match(const_re).try(&.[1])
    end

    # `request_handler_factory` answers 401 to a request the auth
    # middleware did not authenticate while the view's `requires_auth`
    # holds. A value other than `True` may not. A decorator on the verb
    # method (`@require_admin`, read past its wrapped arguments) and a
    # refusal or admin test in its body are checks of their own.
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
    private def true_constant?(source : ::String, name : ::String) : Bool
      return false unless name.matches?(/\A[A-Za-z_]\w*\z/)
      assignments = source.scan(/^#{Regex.escape(name)}\s*(?::[^=\n]+)?=(?!=)\s*(.+?)\s*$/m)
      assignments.size == 1 && assignments[0][1] == "True"
    end

    private def emit_home_assistant_views(path : ::String, lines : Array(::String), source : ::String,
                                          base_path : ::String) : Nil
      lines.each_with_index do |line, class_index|
        next unless line.includes?("HomeAssistantView") && (header = line.match(HA_VIEW_CLASS_RE))
        class_indent = header[1].size
        urls = [] of ::String
        requires_auth = true
        auth_setting = nil
        body_indent = nil
        ((class_index + 1)...lines.size).each do |i|
          stripped = lines[i].lstrip
          next if stripped.empty? || stripped.starts_with?('#')
          indent = lines[i].size - stripped.size
          break if indent <= class_indent
          body_indent ||= indent
          next unless indent == body_indent
          if url = stripped.match(HA_VIEW_URL_RE)
            if literal = url[1]?
              urls.unshift(literal)
            elsif value = ha_string_constant(path, source, base_path, url[2])
              urls.unshift(value)
            end
          elsif extra = stripped.match(HA_VIEW_EXTRA_RE)
            extra[1].scan(HA_VIEW_STRINGS_RE) { |m| urls << m[1] }
          elsif stripped.matches?(HA_VIEW_NO_AUTH_RE)
            requires_auth = false
          elsif setting = stripped.match(HA_VIEW_AUTH_RE)
            auth_setting = "requires_auth = #{setting[1]}" unless setting[1] == "True" || true_constant?(source, setting[1])
          end
        end
        next if urls.empty?

        find_class_http_method_defs(lines, class_index).each do |method, method_index|
          body = extract_function_body(lines, method_index)
          request_params = extract_request_params(body, method, "request")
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

    private def find_class_def(lines : Array(::String), class_name : ::String) : Int32?
      # Compile the name-specific matcher once instead of rebuilding it
      # on every line (and guard with a cheap substring necessary check).
      class_def_re = /^\s*class\s+#{Regex.escape(class_name)}\s*[\(:]/
      lines.each_with_index do |line, idx|
        next unless line.includes?("class") && line.includes?(class_name)
        return idx if line.matches?(class_def_re)
      end
      nil
    end

    private def find_class_http_method_defs(lines : Array(::String), class_index : Int32) : Array(Tuple(::String, Int32))
      class_line = lines[class_index]
      class_indent = class_line.size - class_line.lstrip.size
      methods = [] of Tuple(::String, Int32)

      i = class_index + 1
      while i < lines.size
        line = lines[i]
        unless line.strip.empty?
          indent = line.size - line.lstrip.size
          break if indent <= class_indent

          if line.includes?("def ") && (method_match = line.match(DEF_METHOD_RE))
            methods << {method_match[1].upcase, i}
          end
        end
        i += 1
      end

      methods
    end

    private def find_handler_def(lines : Array(::String), handler_name : ::String) : Int32?
      handler_name = handler_name.split(".").last
      # Imported handlers still need a one-off search in their source file.
      # Compile once per call and gate the match behind a cheap substring
      # check that any real `def <name>` satisfies.
      handler_def_re = /^\s*(async\s+)?def\s+#{handler_name}\s*\(/
      lines.each_with_index do |line, idx|
        next unless line.includes?("def") && line.includes?(handler_name)
        return idx if line.matches?(handler_def_re)
      end
      nil
    end

    private def extract_methods(extra_params : ::String) : Array(::String)
      methods = [] of ::String
      if m = extra_params.match(/methods?\s*=\s*[\[\(]([^\]\)]+)[\]\)]/)
        m[1].scan(/['"]([A-Za-z]+)['"]/) do |method_match|
          methods << method_match[1].upcase
        end
      end
      methods.uniq
    end

    private def collect_app_prefixes(lines : Array(::String)) : Hash(::String, Array(::String))
      prefixes = Hash(::String, Array(::String)).new
      mounts = [] of Tuple(::String, ::String, ::String)

      lines.each_with_index do |line, index|
        stripped = line.gsub(" ", "")
        if stripped.includes?("Application(") && (app_match = stripped.match(APP_PREFIX_RE))
          prefixes[app_match[1]] ||= [""]
        end

        next unless line.includes?(".add_subapp(")

        effective_line = python_paren_delta(line) > 0 ? join_until_python_call_closes(lines, index, line) : line
        effective_line.scan(ADD_SUBAPP_RE) do |mount_match|
          next if mount_match.size < 4
          parent = normalize_receiver(mount_match[1])
          prefix = mount_match[2]
          child = normalize_receiver(mount_match[3])
          mounts << {parent, prefix, child}
          prefixes[child] ||= [] of ::String
        end
      end

      mounted_children = Set(::String).new
      mounts.each { |_, _, child| mounted_children << child }
      mounted_children.each do |child|
        prefixes[child].try(&.delete(""))
      end

      # A parent never seen as `Application()` (imported, say) is a root.
      mounts.each { |parent, _, _| prefixes[parent] ||= [""] }
      # One prefix per simple mount path; a cycle is walked once instead of
      # growing a prefix every lap.
      propagate_mount_prefixes(prefixes, mounts) { |parent_prefix, mount_prefix| Helper.normalized_join(parent_prefix, mount_prefix) }

      # A mount cycle with no unmounted root (`app` mounts `sub` and `sub`
      # mounts `app`) leaves every app with no prefix, which silently
      # dropped all their routes. Fall back to serving them unprefixed.
      prefixes.each_value { |list| list << "" if list.empty? }

      prefixes
    end

    private def collect_route_table_prefixes(lines : Array(::String),
                                             app_prefixes : Hash(::String, Array(::String))) : Hash(::String, Array(::String))
      prefixes = Hash(::String, Array(::String)).new

      lines.each_with_index do |line, index|
        next unless line.includes?(".add_routes(")

        effective_line = python_paren_delta(line) > 0 ? join_until_python_call_closes(lines, index, line) : line
        effective_line.scan(ADD_ROUTES_VAR_RE) do |routes_match|
          next if routes_match.size < 3
          receiver = routes_match[1]
          route_table = routes_match[2]
          prefixes[route_table] ||= [] of ::String
          prefixes_for_receiver(receiver, app_prefixes).each do |prefix|
            prefixes[route_table] << prefix unless prefixes[route_table].includes?(prefix)
          end
        end
      end

      prefixes
    end

    private def collect_route_list_prefixes(lines : Array(::String),
                                            app_prefixes : Hash(::String, Array(::String))) : Hash(Int32, Array(::String))
      route_list_ranges = collect_route_list_ranges(lines)
      prefixes = Hash(Int32, Array(::String)).new do |hash, key|
        hash[key] = [] of ::String
      end

      lines.each_with_index do |line, index|
        next unless line.includes?(".add_routes(")

        effective_line = python_paren_delta(line) > 0 ? join_until_python_call_closes(lines, index, line) : line
        effective_line.scan(ADD_ROUTES_VAR_RE) do |routes_match|
          next if routes_match.size < 3
          receiver = routes_match[1]
          route_list = routes_match[2]
          ranges = route_list_ranges[route_list]?
          next unless ranges

          prefixes_for_receiver(receiver, app_prefixes).each do |prefix|
            ranges.each do |range|
              (range[0]..range[1]).each do |line_index|
                prefixes[line_index] << prefix unless prefixes[line_index].includes?(prefix)
              end
            end
          end
        end
      end

      prefixes
    end

    private def collect_route_list_ranges(lines : Array(::String)) : Hash(::String, Array(Tuple(Int32, Int32)))
      ranges = Hash(::String, Array(Tuple(Int32, Int32))).new do |hash, key|
        hash[key] = [] of Tuple(Int32, Int32)
      end

      lines.each_with_index do |line, index|
        next unless line.includes?("=") && line.includes?("[")
        assignment_match = line.match(LIST_ASSIGN_RE)
        next unless assignment_match

        start_index = index
        end_index = index
        delta = python_bracket_delta(line)
        contains_web_route = line.includes?("web.")
        line_index = index + 1
        while line_index < lines.size && delta > 0
          next_line = lines[line_index]
          contains_web_route = true if next_line.includes?("web.")
          delta += python_bracket_delta(next_line)
          end_index = line_index
          line_index += 1
        end

        next unless contains_web_route
        ranges[assignment_match[1]] << {start_index, end_index}
      end

      ranges
    end

    private def prefixes_for_add_routes_call(line : ::String,
                                             app_prefixes : Hash(::String, Array(::String)),
                                             route_list_prefixes : Hash(Int32, Array(::String)),
                                             line_index : Int32) : Array(::String)
      if line.includes?(".add_routes(") && (add_routes_match = line.match(ADD_ROUTES_CALL_RE))
        prefixes_for_receiver(add_routes_match[1], app_prefixes)
      elsif prefixes = route_list_prefixes[line_index]?
        prefixes
      else
        [""]
      end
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

    DICT_ACCESSORS = {
      "headers" => "header",
      "cookies" => "cookie",
    }

    # Build (and memoize) the request-access regex set for a given
    # request-var name. The patterns interpolate the var name, so they
    # can't be class constants — but there are only a couple of distinct
    # names per app (`request`, `self.request`), so compiling them once
    # per name keeps `extract_request_params` off the PCRE2 JIT path.
    private def request_param_regexes(request_expr : ::String) : RequestParamRegexes
      @request_param_regex_cache[request_expr] ||= begin
        rp = Regex.escape(request_expr)
        RequestParamRegexes.new(
          match_info_bracket: /#{rp}\.match_info\s*\[\s*['"]([^'"]+)['"]\s*\]/,
          match_info_get: /#{rp}\.match_info\.get\s*\(\s*['"]([^'"]+)['"]/,
          query_bracket: /#{rp}\.(?:rel_url\.)?query\s*\[\s*['"]([^'"]+)['"]\s*\]/,
          # `.get(`, `.getall(`, `.getone(`: aiohttp's query is a
          # multidict.MultiDict exposing `getall`/`getone` for repeated
          # keys, reading the same first-arg key as `get`.
          query_get: /#{rp}\.(?:rel_url\.)?query\.get(?:all|one)?\s*\(\s*['"]([^'"]+)['"]/,
          json_assign: /([a-zA-Z_][a-zA-Z0-9_]*)\s*=\s*await\s+#{rp}\.json\s*\(/,
          json_await: /await\s+#{rp}\.json\s*\(/,
          post_assign: /([a-zA-Z_][a-zA-Z0-9_]*)\s*=\s*await\s+#{rp}\.post\s*\(/,
          post_await: /await\s+#{rp}\.post\s*\(/,
          dict: DICT_ACCESSORS.map do |accessor, param_type|
            # `request.headers` is a CIMultiDict exposing `getall`/`getone`
            # for repeated keys; `.get(?:all|one)?` reads the same first-arg
            # key. `request.cookies` has no such methods, so widening it is
            # inert (no real `cookies.getall(...)` call to match).
            {accessor, param_type,
             /#{rp}\.#{accessor}\.get(?:all|one)?\s*\(\s*['"]([^'"]+)['"]/,
             /#{rp}\.#{accessor}\s*\[\s*['"]([^'"]+)['"]\s*\]/}
          end,
        )
      end
    end

    private def extract_request_params(body : ::String, method : ::String, request_expr : ::String = "request") : Array(Param)
      params = [] of Param
      seen = Set(::String).new
      res = request_param_regexes(request_expr)

      record = ->(name : ::String, type : ::String) do
        key = "#{type}:#{name}"
        params << Param.new(name, "", type) if seen.add?(key)
      end

      # Guard each group with a cheap substring check on the distinctive
      # accessor — a necessary condition for the match — so a handler body
      # that never touches an accessor pays nothing for it.

      # request.match_info["name"] / .get("name") — path parameter access
      if body.includes?(".match_info")
        body.scan(res.match_info_bracket) do |m|
          record.call(m[1], "path")
        end
        body.scan(res.match_info_get) do |m|
          record.call(m[1], "path")
        end
      end

      # request.query["x"] / request.query.get("x") / request.rel_url.query[...]
      if body.includes?(".query")
        body.scan(res.query_bracket) do |m|
          record.call(m[1], "query")
        end
        body.scan(res.query_get) do |m|
          record.call(m[1], "query")
        end
      end

      res.dict.each do |accessor, param_type, get_re, bracket_re|
        next unless body.includes?(".#{accessor}")
        body.scan(get_re) do |m|
          record.call(m[1], param_type)
        end
        body.scan(bracket_re) do |m|
          record.call(m[1], param_type)
        end
      end

      # JSON body: await request.json() and subsequent dict access on the returned var.
      if body.includes?(".json")
        json_vars = [] of ::String
        body.scan(res.json_assign) do |m|
          json_vars << m[1]
        end

        # If request.json() is awaited at all, flag the body with a generic entry.
        if body.match(res.json_await)
          record.call("body", "json") if json_vars.empty?
        end

        json_vars.each do |var|
          bracket_re, get_re = body_var_access_regexes(var)
          body.scan(bracket_re) do |m|
            record.call(m[1], "json")
          end
          body.scan(get_re) do |m|
            record.call(m[1], "json")
          end
        end
      end

      # Form body: await request.post()
      if body.includes?(".post")
        form_vars = [] of ::String
        body.scan(res.post_assign) do |m|
          form_vars << m[1]
        end

        if body.match(res.post_await)
          record.call("body", "form") if form_vars.empty?
        end

        form_vars.each do |var|
          bracket_re, get_re = body_var_access_regexes(var)
          body.scan(bracket_re) do |m|
            record.call(m[1], "form")
          end
          body.scan(get_re) do |m|
            record.call(m[1], "form")
          end
        end
      end

      params
    end
  end
end
