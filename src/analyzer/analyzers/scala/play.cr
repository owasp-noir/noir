require "../../../miniparsers/scala_syntax"
require "../../../utils/url_path"
require "../../engines/play_route_support"
require "../../../models/analyzer"
require "../../../miniparsers/scala_callee_extractor"
require "../../../minilexers/scala_lexer"

module Analyzer::Scala
  class Play < Analyzer
    analyzer_for "scala_play"

    include PlayRouteSupport

    # Stores parsed controller methods with their parameters
    alias ControllerMethod = NamedTuple(headers: Array(String), cookies: Array(String), query: Array(String), body_type: String?, callees: Array(Noir::ScalaCalleeExtractor::Entry), handler: Handler)
    alias ScopedKey = Tuple(String, String)
    alias Syntax = Noir::ScalaSyntax

    def analyze
      file_list = all_files()
      routes_files = [] of String
      scala_files = [] of String
      @scala_paths = [] of String

      # First pass: find all routes files and Scala controller files
      file_list.each do |path|
        # Skip test sources: Play's own repo parks ~300 phantom
        # endpoints in `dev-mode/sbt-plugin/src/sbt-test/.../conf/routes`
        # (sbt-plugin test fixtures) and `dev-mode/play-routes-compiler/
        # src/test/resources/*.routes`. Both `/src/test/` (Maven/Gradle
        # convention) and `/src/sbt-test/` (sbt-plugin's per-fixture
        # test trees) are unambiguous — production code never adopts
        # either.
        # Scan-base-relative, never absolute: a `src/test/` directory
        # ABOVE the scan base is not this project's test tree.
        relative = base_relative_path(path)
        next if relative.includes?("/src/test/") || relative.includes?("/src/sbt-test/")

        if path.ends_with?("routes") || path.ends_with?("routes.conf") || path.includes?("/conf/routes")
          routes_files << path
        elsif path.ends_with?(".scala")
          @scala_paths << path
          scala_files << path if play_controller_file?(path)
        end
      end

      # Parse controller files to build method map
      controller_methods = parse_controller_files(scala_files)
      routes_by_key = index_routes_files(routes_files)
      included_routes = collect_included_routes(routes_files, routes_by_key)
      top_level_routes = routes_files.reject { |path| included_routes.includes?(path) }
      top_level_routes = routes_files if top_level_routes.empty?

      # Process each routes file
      top_level_routes.each do |routes_path|
        process_routes_file(routes_path, controller_methods, routes_by_key, "", Set(String).new)
      end

      # `Router.from { case ... }` built in code (an `ApplicationLoader`'s
      # components) is served without any routes file naming it.
      @scala_paths.each do |path|
        next if @sird_router_paths.includes?(path) || play_test_source?(path)
        content = read_file_content(path)
        next unless content.includes?("Router.from") && content.includes?("play.api.routing")
        process_router_from_blocks(path, content)
      end

      Fiber.yield
      @result
    end

    # All `.scala` paths in the scan, used to resolve SIRD/SimpleRouter
    # classes referenced from `->` include lines that are not routes files.
    @scala_paths = [] of String
    # Files already read as the SIRD router of a routes-file `->` include.
    @sird_router_paths = Set(String).new
    @play_project_dirs = Hash(String, Bool).new

    # Under a Play project's own `test/` root (the sbt layout's sibling of
    # `app/`), as opposed to a `test` package inside `app/`.
    # Only `test/` at or below the scan base counts.
    private def play_test_source?(path : String) : Bool
      relative = base_relative_path(path)
      return false unless relative.includes?("test/")
      offset = Math.max(path.size - relative.size - 1, 0)
      while at = path.index("/test/", offset)
        offset = at + 1
        parent = path[0...at]
        return true if @play_project_dirs[parent] ||= Dir.exists?(File.join(parent, "app")) || Dir.exists?(File.join(parent, "conf"))
      end
      false
    end

    # Decide whether a `.scala` file holds Play controllers. The
    # `controllers` package is conventional, but Play resolves actions
    # by the fully-qualified name in the `routes` file, so controllers
    # routinely live in other packages. Gating on the `play.api.mvc`
    # marker recovers those — otherwise their header/cookie/body params
    # and callees are dropped. SIRD/SimpleRouter resolution still walks
    # every `.scala` path via `@scala_paths`, so this only governs the
    # controller-method enrichment map.
    private def play_controller_file?(path : String) : Bool
      return true if path.includes?("/controllers/")
      read_file_content(path).includes?("play.api.mvc")
    end

    # Parse Scala controller files to extract header, cookie, and body parameters
    private def parse_controller_files(scala_files : Array(String)) : Hash(ScopedKey, ControllerMethod)
      controller_methods = Hash(ScopedKey, ControllerMethod).new
      want_callees = callees_needed?

      scala_files.each do |path|
        # Parse original literals. Blanking an interpolation before parsing
        # can turn its nested quotes into unbalanced Scala tokens.
        content = read_file_content(path)
        base_path = configured_base_for(path)
        Syntax.parse(content) do |root|
          package_name = root.children.find { |child| child.kind == "package_clause" }.try(&.field("name")).try(&.text) || ""
          seen_methods = Set(Tuple(String, String)).new
          root.each("function_definition") do |method|
            owner = method.ancestor("class_definition", "object_definition", "trait_definition", "function_definition") || next
            next if owner.kind == "function_definition"
            class_name = owner.field("name").try(&.text) || next
            method_name = method.field("name").try(&.text) || next
            next unless seen_methods.add?({class_name, method_name})
            definition = method.field("body") || next
            body = definition.body || definition
            method_body = body.text.lchop('{').rchop('}')
            headers = [] of String
            cookies = [] of String
            query = [] of String
            body_type : String? = nil

            body.each_call do |call|
              key = call.args.first?.try(&.string_value) || next
              fn = call.function.text.gsub(/\s+/, "")
              case fn
              when /(?:^|\.)headers(?:\.get)?$/                        then headers << key unless headers.includes?(key)
              when /(?:^|\.)cookies\.get$/                             then cookies << key unless cookies.includes?(key)
              when /(?:^|\.)(?:getQueryString|queryString(?:\.get)?)$/ then query << key unless query.includes?(key)
              end
            end

            body_source = Noir::ScalaLexer.new(method.text).code.join
            if body_source.includes?("body") || body_source.includes?("parse") ||
               body_source.includes?("xml") || body_source.includes?("Xml") ||
               body_source.includes?("json") || body_source.includes?("Json") ||
               body_source.includes?("form") || body_source.includes?("Form") ||
               body_source.includes?("multipart") || body_source.includes?("text") ||
               body_source.includes?("raw")
              if body_source.match(/request\s*\.\s*body\s*\.\s*asJson|parse\s*\.\s*json|Json\s*\.\s*parse|\.body\s*\.\s*asJson|\.body\s*\.\s*asOpt|\.body\s*\.\s*as\s*\[/)
                body_type = "json"
              elsif body_source.match(/request\s*\.\s*body\s*\.\s*as(?:FormUrlEncoded|MultipartFormData)|parse\s*\.\s*(?:form|multipartFormData|tolerantFormUrlEncoded)/)
                body_type = "form"
              elsif body_source.match(/request\s*\.\s*body\s*\.\s*asXml|parse\s*\.\s*(?:xml|tolerantXml)/)
                body_type = "xml"
              elsif body_source.match(/request\s*\.\s*body\s*\.\s*as(?:Text|Raw|Bytes)|parse\s*\.\s*(?:text|raw|tolerantText)/)
                body_type = "body"
              end
            end

            full_method_name = package_name.empty? ? "#{class_name}.#{method_name}" : "#{package_name}.#{class_name}.#{method_name}"

            callees = if want_callees
                        start_line = body.row + 1
                        Noir::ScalaCalleeExtractor.callees_for_body(method_body, path, start_line)
                      else
                        [] of Noir::ScalaCalleeExtractor::Entry
                      end
            # The action itself: where an agent opens the route's code, and
            # where the auth tagger finds `silhouette.SecuredAction { ... }`
            # and other action wrappers (the routes line names none of them).
            handler = Handler.new("#{class_name}.#{method_name}", path, method.row + 1)
            controller_methods[{base_path, full_method_name}] = {headers: headers, cookies: cookies, query: query, body_type: body_type, callees: callees, handler: handler}
          end
        end
      end

      controller_methods
    end

    # Process a Play routes file
    private def process_routes_file(path : String,
                                    controller_methods : Hash(ScopedKey, ControllerMethod),
                                    routes_by_key : Hash(ScopedKey, Array(String)),
                                    prefix : String,
                                    seen : Set(String))
      return if seen.includes?(path)

      seen << path
      content = read_file_content(path)
      lines = content.split('\n')

      lines.each_with_index do |line, index|
        stripped_line = line.strip

        # Skip comments and empty lines
        next if stripped_line.empty? || stripped_line.starts_with?("#")

        if include_match = stripped_line.match(/^->\s+([^\s]+)\s+(.+)$/)
          include_prefix = include_match[1]
          include_target = include_match[2]
          if included_path = resolve_included_routes_file(include_target, routes_by_key, path)
            process_routes_file(included_path, controller_methods, routes_by_key, Noir::URLPath.join_trimmed(prefix, include_prefix), seen)
          elsif router = resolve_sird_router(include_target, path)
            # The include target is a programmatic SIRD router class
            # (`-> /v1/posts v1.post.PostRouter`), not a routes file.
            process_sird_router(router, Noir::URLPath.join_trimmed(prefix, include_prefix))
          end
          next
        end

        # Match route definitions: METHOD /path controller.action
        # Example: GET /users/:id controllers.Users.show(id: Long)
        if route_match = stripped_line.match(/^(GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)\s+([^\s]+)\s+(.+)/)
          method = route_match[1]
          route_path = join_included_route(prefix, route_match[2])
          action = route_match[3]

          endpoint = create_endpoint(route_path, method, path, index + 1)

          extract_path_params(endpoint, route_path)

          # Extract query parameters from action signature
          extract_params_from_action(endpoint, action)

          # Extract controller method name and add header/cookie/body params.
          # `Endpoint` is a struct, so the action's handler comes back here
          # rather than being assigned on the callee's copy.
          if handler = extract_controller_params(endpoint, action, controller_methods, path)
            endpoint.handler ||= handler
          end

          @result << endpoint
        end
      end

      seen.delete(path)
    end

    private def index_routes_files(routes_files : Array(String)) : Hash(ScopedKey, Array(String))
      index = Hash(ScopedKey, Array(String)).new { |hash, key| hash[key] = [] of String }

      routes_files.each do |path|
        base_path = configured_base_for(path)
        basename = File.basename(path)
        index[{base_path, basename}] << path

        if basename == "routes" || basename == "routes.conf"
          index[{base_path, "Routes"}] << path
          index[{base_path, "router.Routes"}] << path
        elsif match = basename.match(/^(.+)\.routes$/)
          name = match[1]
          index[{base_path, name}] << path
          index[{base_path, "#{name}.Routes"}] << path
        end
      end

      index
    end

    private def resolve_included_routes_file(target : String,
                                             routes_by_key : Hash(ScopedKey, Array(String)),
                                             including_path : String) : String?
      key = target.split(/\s|\(/).first.strip
      key = key.lchop("@")
      candidates = [key]

      if key.ends_with?(".Routes")
        candidates << key[0...(key.size - ".Routes".size)]
      else
        candidates << "#{key}.Routes"
      end

      including_dir = File.dirname(including_path)
      including_base = configured_base_for(including_path)
      candidates.each do |candidate|
        paths = routes_by_key[{including_base, candidate}]?
        next unless paths

        if local_path = paths.find { |path| File.dirname(path) == including_dir }
          return local_path
        end
      end

      candidates.each do |candidate|
        paths = routes_by_key[{including_base, candidate}]?
        return paths.first if paths && paths.size == 1
      end

      nil
    end

    # Join a mount prefix onto a route defined in an included routes file, but
    # don't double the prefix when the included file already carries it.
    # Standard Play sub-routes are relative (`-> /appeal appeal.Routes` over
    # `GET /landing` → `/appeal/landing`), but large apps such as lila write the
    # full path in the sub-file (`GET /appeal/landing`), where prepending again
    # would yield `/appeal/appeal/landing`. The boundary check (exact match or
    # `prefix/…`) keeps a coincidental relative path like `/appeals` prefixed.
    private def join_included_route(prefix : String, suffix : String) : String
      return Noir::URLPath.join_trimmed(prefix, suffix) if prefix.empty?

      normalized_prefix = prefix.rstrip('/')
      normalized_suffix = suffix.starts_with?('/') ? suffix : "/#{suffix}"
      if normalized_suffix == normalized_prefix || normalized_suffix.starts_with?("#{normalized_prefix}/")
        return normalized_suffix
      end

      Noir::URLPath.join_trimmed(prefix, suffix)
    end

    private def request_route_param_type?(param_type : String?) : Bool
      return false unless param_type

      normalized = param_type.gsub(/\s+/, "")
      normalized == "Request" || normalized == "RequestHeader" || normalized == "MessagesRequest" ||
        normalized.ends_with?(".Request") || normalized.ends_with?(".RequestHeader") || normalized.ends_with?(".MessagesRequest")
    end

    # Extract header, cookie, query and body parameters from controller
    # method, and return the action as the route's handler.
    private def extract_controller_params(endpoint : Endpoint,
                                          action : String,
                                          controller_methods : Hash(ScopedKey, ControllerMethod),
                                          routes_path : String) : Handler?
      # Extract controller method name from action
      # Example: controllers.Users.show(id: Long) -> controllers.Users.show
      method_name = action.split("(").first.strip.lchop("@")

      # Look up the controller method
      if method_info = controller_methods[{configured_base_for(routes_path), method_name}]?
        # Add header parameters
        method_info[:headers].each do |header|
          endpoint.push_param(Param.new(header, "", "header"))
        end

        # Add cookie parameters
        method_info[:cookies].each do |cookie|
          endpoint.push_param(Param.new(cookie, "", "cookie"))
        end

        # Add query parameters the action reads that the route signature
        # does not already bind.
        method_info[:query].each do |name|
          next if endpoint.params.any? { |p| p.name == name && (p.param_type == "query" || p.param_type == "path") }
          endpoint.push_param(Param.new(name, "", "query"))
        end

        # Add body parameter if body type detected
        if body_type = method_info[:body_type]
          unless endpoint.params.any? { |p| p.name == "body" }
            endpoint.push_param(Param.new("body", "", body_type))
          end
        end

        method_info[:callees].each do |name, path, line|
          endpoint.push_callee(Callee.new(name, path: path, line: line))
        end

        # A fresh copy per route: several routes can name one action.
        handler = method_info[:handler]
        Handler.new(handler.name, handler.path, handler.line)
      end
    end

    # Resolve an `->` include target to a programmatic SIRD router class file.
    # Play lets routes delegate to a `SimpleRouter`/`Router` whose routing is a
    # PartialFunction (`-> /v1/posts v1.post.PostRouter`); these never resolve
    # to a `.routes` file, so the routes-file pass alone misses every endpoint.
    private def resolve_sird_router(target : String, including_path : String) : NamedTuple(path: String, content: String, class_name: String)?
      return if @scala_paths.empty?

      key = target.split(/\s|\(/).first.strip.lchop("@")
      class_name = key.split(".").last
      return if class_name.empty?

      filename = "#{class_name}.scala"
      including_base = configured_base_for(including_path)
      candidates = @scala_paths.select { |path| configured_base_for(path) == including_base }
      candidates = @scala_paths if candidates.empty?

      # Hoisted out of the loop: an interpolated regex literal recompiles
      # (PCRE2 JIT) on every evaluation, i.e. once per candidate file.
      class_decl_regex = /\b(?:class|object|trait)\s+#{Regex.escape(class_name)}\b/

      candidates.each do |path|
        next unless File.basename(path) == filename
        content = read_file_content(path)
        next unless content.match(class_decl_regex)
        next unless content.includes?("SimpleRouter") ||
                    content.includes?("Router.from") ||
                    content.includes?("routing.sird") ||
                    content.match(/extends\s+[\w.]*Router\b/)
        return {path: path, content: content, class_name: class_name}
      end

      nil
    end

    # Emit endpoints for a SIRD router's `routes` PartialFunction.
    private def process_sird_router(router : NamedTuple(path: String, content: String, class_name: String), prefix : String)
      @sird_router_paths << router[:path]
      Syntax.parse(router[:content]) do |root|
        root.each("case_clause") do |clause|
          next unless clause.binding == "routes"
          owner = clause.ancestor("class_definition", "object_definition", "trait_definition")
          next unless owner.try(&.field("name")).try(&.text) == router[:class_name]
          emit_sird_case(clause, router[:path], prefix)
        end
      end
    end

    # Prefixes can decorate Router.from directly or a named router later.
    private def process_router_from_blocks(path : String, source : String)
      Syntax.parse(source) do |root|
        mounts = Hash(String, Array(Tuple(String, Array(String)))).new
        root.each("call_expression", "infix_expression") do |node|
          if node.operator == "withPrefix"
            receiver = node.field("left") || next
            arg = node.field("right") || next
            arg = arg.children.first? || next if arg.kind == "parenthesized_expression"
          elsif node.name == "withPrefix"
            receiver = node.function.field("value") || next
            arg = node.args.first? || next
          else
            next
          end
          prefix = if literal = arg.string_value
                     normalize_sird_path(literal)
                   elsif arg.kind == "identifier"
                     {"/:#{arg.text}", [arg.text]}
                   else
                     next
                   end
          (mounts[receiver.text] ||= [] of Tuple(String, Array(String))) << prefix
        end

        root.each_call do |call|
          next unless call.function.text == "Router.from"
          body = call.body || next
          prefixes = mounts[call.text]? || call.binding.try { |name| mounts[name]? } || [{"", [] of String}]
          body.children.each do |clause|
            next unless clause.kind == "case_clause"
            prefixes.uniq.each { |(prefix, params)| emit_sird_case(clause, path, prefix, params) }
          end
        end
      end
    end

    private def emit_sird_case(clause : Syntax, path : String, prefix : String, prefix_params = [] of String)
      pattern = clause.field("pattern") || return
      method = pattern.field("type").try(&.text) || return
      return unless method.in?("GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS")
      route = pattern.field("pattern").try(&.text) || return
      return unless route.starts_with?(%(p"))
      url_path, params = normalize_sird_path(route[2...-1])
      full_path = Noir::URLPath.join_trimmed(prefix, url_path)
      full_path = "/" if full_path.empty?
      endpoint = create_endpoint(full_path, method, path, clause.row + 1)
      (prefix_params + params).each do |param_name|
        endpoint.push_param(Param.new(param_name, "", "path"))
      end
      @result << endpoint
    end

    # Convert a SIRD `p"..."` path pattern to a `:param` URL and collect its
    # path params. Handles `$name`, `${name}` and `$name<regex>` interpolations.
    private def normalize_sird_path(pattern : String) : Tuple(String, Array(String))
      path, names = Noir::URLPath.rewrite_names(pattern, /\$\{(\w+)\}|\$(\w+)(?:<[^>]*>)?/, colon: true) do |match|
        match[1]? || match[2]
      end
      {Noir::URLPath.normalize(path), names}
    end
  end
end
