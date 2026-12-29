require "../../../miniparsers/python"
require "../../../miniparsers/python_route_extractor"
require "../../../miniparsers/python_route_extractor_ts"
require "../../engines/python_engine"
require "./flask_family"
require "./flask_reqparse"
require "../../../utils/worker_threads"
require "../../../utils/python_mro"
require "../../../tagger/framework_taggers/python/python_auth_access"

module Analyzer::Python
  class Flask < PythonEngine
    include FlaskFamily
    include FlaskReqparse
    analyzer_for "python_flask"

    alias Registration = Noir::PythonSourceIndex::Call

    # Source-ownership and add_url_rule helpers — same constant-only
    # interpolation (DOT_NATION), hoisted so the per-file/per-call sites
    # don't recompile them. VIEW_FUNC_KWARG_RE has no whitespace tolerance
    # (unlike Quart's) because Flask's add_url_rule args are matched on
    # space-stripped lines.
    ROUTE_DECORATOR_RE  = /^\s*@\s*#{DOT_NATION}\s*\.\s*(?:route|get|post|put|patch|delete|head|options|trace|query)\s*\(/m
    ROUTE_REGISTRAR_RE  = /\b#{DOT_NATION}\s*\.\s*(?:add_url_rule|register_blueprint)\s*\(/
    VIEW_FUNC_KWARG_RE  = /view_func=(#{DOT_NATION})(?:,|\)|$)/
    DOTTED_REFERENCE_RE = /^#{DOT_NATION}$/
    # `view_func=` extractors for the add_url_rule scan below — same
    # constant-only interpolation, hoisted so they aren't rebuilt on every
    # `add_url_rule(...)` match found in a file.
    VIEW_FUNC_AS_VIEW_RE = /view_func=(#{PYTHON_VAR_NAME_REGEX})\.as_view\([rf]?['"]([^'"]*)['"][,)]/
    VIEW_FUNC_VAR_RE     = /view_func=(#{PYTHON_VAR_NAME_REGEX})[,\)]/

    private record DecoratedRoute, line : Int32, path : ::String, url : ::String, methods : Array(::String), definition : Int32
    @routes = Hash(::String, Array(DecoratedRoute)).new
    # {line, file, rule, class name, view name, methods, resolved class}:
    # the resolved `{file, class line}` is set when the registration names
    # its view class by an expression `resolve_view_target` followed.
    alias ClassView = Tuple(Int32, ::String, ::String, ::String, ::String, Array(::String), Tuple(::String, Int32)?)
    @class_views = Hash(::String, Array(ClassView)).new
    @function_views = [] of Tuple(Endpoint, ::String, ::String)

    def analyze
      state = BlueprintScanState.empty
      fab = FabState.new

      # Sequential: blueprint/namespace maps accumulate across files.
      python_files = python_source_files
      prefetch_flask_parses(python_files)
      base_paths.each { |base| state.app_instances[{base, "app"}] ||= "" } # Common Flask instance name
      each_python_source do |path, current_base_path|
        @logger.debug "Analyzing #{path}"

        isolating_file_errors(path) do
          file_content = fetch_file_content(path)
          unless flask_relevant_file?(path, file_content)
            # A pure ASGI parent may import its Flask child. Read only
            # WSGI mounts here, never the parent's decorators.
            if file_content.includes?("WSGIMiddleware") && file_content.includes?(".mount")
              record_wsgi_mounts(path, Noir::PythonSourceIndex.parse(file_content), state)
            end
            next
          end
          collect_flask_appbuilder_classes(path, current_base_path, file_content, fab)
          analyze_flask_source(path, current_base_path, file_content, state)
        end
      end

      resolve_blueprint_prefixes(state)
      resolve_api_prefixes(state)
      emit_flask_appbuilder_endpoints(fab)
      emit_route_endpoints(state)
      emit_class_view_endpoints(state)
      emit_function_view_endpoints(state)

      Fiber.yield
      result
    end

    # Everything the per-line construct handlers share while scanning one
    # source file. A class rather than a record because `import_map_cache`
    # is memoised lazily by two of the handlers and the memo has to survive
    # across handler calls.
    private class SourceScan
      getter path : ::String
      getter base_path : ::String
      getter source : ::String
      getter lines : Array(::String)
      # Flask / Blueprint / Api instance name -> URL prefix, for this file.
      getter api_instances : Hash(::String, ::String)
      getter view_assignments = Hash(::String, ::String).new
      getter class_view_candidates = Set(::String).new
      property import_map_cache : Hash(::String, Tuple(::String, Int32))? = nil
      # Whether a `routes=` keyword can occur anywhere in the file.
      getter docstring_flags : Array(Bool) { Helper.docstring_line_flags(@lines) }

      def initialize(@path, @base_path, @source, @lines, @api_instances)
      end
    end

    # A FastAPI or Starlette parent can serve a Flask application via a
    # WSGI adapter. Only accept a direct call to an imported adapter, and
    # keep the parent's own decorators out of the Flask route set.
    private def record_wsgi_mounts(path : ::String, syntax : Noir::PythonSourceIndex, state : BlueprintScanState)
      adapters = syntax.imports.compact_map do |item|
        item.name if item.target.in?("a2wsgi.WSGIMiddleware", "starlette.middleware.wsgi.WSGIMiddleware", "fastapi.middleware.wsgi.WSGIMiddleware")
      end
      return if adapters.empty?
      constructors = syntax.imports.compact_map do |item|
        item.name if item.target.in?("fastapi.FastAPI", "starlette.applications.Starlette")
      end
      parents = syntax.calls.compact_map { |call| call.binding if constructors.includes?(call.callee) }.to_set
      children = syntax.calls.compact_map { |call| call.binding if call.name == "Flask" }.to_set
      syntax.calls.each do |call|
        next unless call.name == "mount" && parents.includes?(call.receiver)
        url = call.argument(0, "path").try(&.literal) || next
        target = call.argument(1, "app") || next
        next unless target.kind == "call" && adapters.includes?(target.reference)
        adapter = Noir::PythonSourceIndex.parse(target.value).calls.first? || next
        child = adapter.argument(0, "app") || next
        next unless child.kind.in?("identifier", "attribute")
        if children.includes?(child.value)
          owner, name = path, child.value
        else
          next if syntax.assignments.any? { |item| item.name == child.value.partition('.')[0] }
          owner, name = imported_declaration(path, child.value) || next
          child_syntax = Noir::PythonSourceIndex.parse(fetch_file_content(owner))
          next unless child_syntax.calls.any? { |item| !item.scope && item.name == "Flask" && item.binding == name }
        end
        add_registered_prefix(state.register_blueprint, owner, name, url.rstrip('/'))
      end
      parents
    end

    private def analyze_flask_source(path : ::String, current_base_path : ::String,
                                     file_content : ::String, state : BlueprintScanState) : Nil
      lines = fetch_file_lines(path)
      # `@expose` routes are resolved in a second pass (the class that
      # pins `route_base`/`resource_name` can live in any file); a source
      # that carries nothing else has no work left here.
      return if flask_appbuilder_only_source?(file_content)

      api_instances = Hash(::String, ::String).new
      state.path_api_instances[path] = api_instances

      # add_resource registrars: the standard `add_resource` plus any
      # Api-subclass wrapper methods defined in this file. Alias-free
      # files (the overwhelming majority) reuse the hoisted constants
      # so nothing is recompiled or allocated per file.
      ts_decorations, ts_blueprints = Noir::TreeSitterPythonRouteExtractor.extract_decorations_and_blueprints(
        file_content, ["flask"], rule_wrappers: true
      )
      syntax = python_syntax(lines)
      asgi_apps = record_wsgi_mounts(path, syntax, state)
      ts_decorations.each do |decoration|
        next if asgi_apps.try(&.includes?(decoration.router_name))
        next unless decoration.rule_wrapper.empty? || serves_rule_unchanged?(path, decoration.rule_wrapper)
        decoration.paths.each do |url|
          entry = DecoratedRoute.new(decoration.decorator_line, path, url, decoration.methods, decoration.def_line)
          (@routes[decoration.router_name] ||= [] of DecoratedRoute) << entry
        end
      end

      ts_blueprints.each do |bp|
        state.blueprint_prefixes[{current_base_path, bp.name}] ||= bp.prefix
        api_instances[bp.name] ||= bp.prefix
      end

      fs = SourceScan.new(path, current_base_path, file_content, lines, api_instances)
      restful = syntax.imports.any? { |item| item.target.split('.').first.in?("flask_restx", "flask_restful") }
      registrars = Set{"add_resource"}
      syntax.calls.each do |call|
        # A registration inside a function can see a module binding
        # below its definition. Collect candidates before resolving views.
        if call.name == "as_view"
          call.binding.try { |name| fs.class_view_candidates << name }
        end
        next unless call.name == "add_resource" && (owner = call.scope) && (function = syntax.function_rows[owner]?)
        registrars << function.name if function.params.first(2).map(&.name) == %w[self resource]
      end
      syntax.calls.each do |call|
        if call.name.ends_with?("Api") && call.binding
          record_api_instance(fs, state, call, restful)
        elsif registrars.includes?(call.name)
          record_resource(fs, call)
        elsif call.keyword("routes")
          emit_view_registration_routes(fs, state, call)
        end
        case call.name
        when "Flask"
          name = call.binding || next
          api_instances[name] ||= ""
          state.app_instances[{current_base_path, name}] ||= ""
          next if call.keyword("static_folder") == "None"
          static = call.args.find(&.keyword.==("static_url_path")).try(&.literal) || next
          result << Endpoint.new(static_route_path(static), "GET", Details.new(PathInfo.new(path, call.row + 1)))
        when "init_app"
          if get_parser(path).@global_variables.has_key?(call.receiver)
            api_instances[call.receiver] ||= ""
          end
        when "add_namespace"
          record_namespace(fs, state, call)
        when "as_view"
          call.binding.try { |name| fs.view_assignments[name] = call.receiver }
        when "add_url_rule"
          record_url_rule(fs, state, call)
        when "register_blueprint"
          record_family_blueprint_registration(path, current_base_path, lines, api_instances, state, call)
        when "include_router"
          name = call.argument(0, "router").try(&.reference) || next
          prefix = call.args.find(&.keyword.==("prefix")).try(&.literal) || next
          declaration = blueprint_declaration(path, name) || next
          add_registered_prefix(state.register_blueprint, declaration[0], declaration[1], prefix)
        end
      end
    end

    # Identify Flask instance assignments
    private def record_api_instance(fs : SourceScan, state : BlueprintScanState, call : Registration, restful : Bool) : Nil
      name = call.binding || return
      host = call.argument(0, "app").try(&.reference)
      prefix = call.args.find(&.keyword.==("prefix")).try(&.literal).to_s
      state.api_hosts << {fs.path, name, host, prefix} if restful
      parent = if host
                 fs.api_instances[host]? || state.app_instances[{fs.base_path, host}]? || state.blueprint_prefixes[{fs.base_path, host}]?
               end
      if parent
        fs.api_instances[name] ||= join_flask_paths(parent, prefix)
      elsif restful
        fs.api_instances[name] ||= prefix
      end
    end

    private def record_namespace(fs : SourceScan, state : BlueprintScanState, call : Registration) : Nil
      parent = fs.api_instances[call.receiver]? || return
      name = call.argument(0, "ns").try(&.reference) || return
      parser = get_parser(fs.path)
      variable = parser.@global_variables[name]? || return
      return unless variable.type == "Namespace"
      mount = call.argument(1, "path").try(&.literal)
      resolved = if mount
                   joined = File.join(parent, mount)
                   joined.starts_with?("/") ? joined : "/#{joined}"
                 else
                   extract_namespace_prefix(parser, name, parent)
                 end
      fs.api_instances[variable.name] = resolved if variable.path == fs.path
      state.namespace_mounts << {fs.path, call.receiver, name, variable.path, variable.name, mount}
    end

    private def emit_view_registration_routes(fs : SourceScan, state : BlueprintScanState, call : Registration) : Nil
      router_name = call.args.first?.try(&.reference) || return
      return unless state.blueprint_prefixes.has_key?({fs.base_path, router_name}) || fs.api_instances.has_key?(router_name)
      kind = registration_helper(fs, call.callee) || return
      return if kind == :unresolved && !call.keyword("view_func")
      routes = call.args.find(&.keyword.==("routes")) || return
      paths = routes.strings || return
      return unless paths.size == routes.elements.try(&.size)
      rest = call.args[1..].reject(&.keyword.==("routes")).join(",", &.text).gsub(" ", "")
      paths.each do |url|
        record_add_url_rule_view(fs, state, call.row, router_name, url, rest, resolve_view_target(fs, rest, call.row))
      end
    end

    @registration_helper_cache = Hash(::String, Symbol?).new

    # `:exact` when `helper`'s definition registers each of its `routes`
    # unchanged, `:unresolved` when the definition cannot be found (taken
    # at its call shape), nil when it is found and does anything else: a
    # helper that rewrites the rule (`"/v2" + route`) or registers under a
    # condition would put the call-site path on the wrong URL.
    private def registration_helper(fs : SourceScan, helper : ::String) : Symbol?
      name = helper.split('.').last
      if def_index = find_function_def(fs.lines, name)
        return registers_each_route?(fs.lines, def_index) ? :exact : nil
      end
      import_map = (fs.import_map_cache ||= find_imported_modules(fs.base_path, fs.path, fs.source))
      resolved = resolve_external_handler(helper, fs.path, import_map) || return :unresolved
      def_path, def_name = resolved
      cache_key = "#{def_path}\0#{def_name}"
      return @registration_helper_cache[cache_key] if @registration_helper_cache.has_key?(cache_key)
      lines = File.exists?(def_path) ? fetch_file_lines(def_path) : [] of ::String
      @registration_helper_cache[cache_key] = if index = find_function_def(lines, def_name)
                                                registers_each_route?(lines, index) ? :exact : nil
                                              else
                                                :unresolved
                                              end
    end

    # The def at `lines[def_index]` runs `for r in routes:` at its body's
    # top level, and that loop's first statement is `<x>.add_url_rule(r, ...)`.
    private def registers_each_route?(lines : Array(::String), def_index : Int32) : Bool
      body = def_index
      depth = python_paren_delta(lines[def_index])
      while depth > 0 && body + 1 < lines.size
        body += 1
        depth += python_paren_delta(lines[body])
      end
      def_indent = indent_of(lines[def_index])
      body_indent = nil
      i = body + 1
      while i < lines.size
        line = lines[i]
        i += 1
        next if line.blank? || line.lstrip.starts_with?('#')
        indent = indent_of(line)
        break if indent <= def_indent
        body_indent ||= indent
        next unless indent == body_indent
        loop_match = line.match(/\A\s*for\s+(#{PYTHON_VAR_NAME_REGEX})\s+in\s+routes\s*:\s*(?:#.*)?\z/) || next
        nxt = lines[i...].find { |l| !l.blank? && !l.lstrip.starts_with?('#') } || return false
        return indent_of(nxt) > indent &&
          nxt.matches?(/\A\s*#{DOT_NATION}\.add_url_rule\(\s*#{loop_match[1]}\s*[,)]/)
      end
      false
    end

    @rule_wrapper_verdicts = Hash(Tuple(::String, ::String), Bool).new

    # Whether `name` (called in `path` to wrap a route rule) is defined to
    # hand its rule back unchanged on some path (`return rule`), so the
    # literal is the path served by default. Redash's `org_scoped_rule`
    # prepends `/<org_slug>` only when a setting is on; a wrapper that
    # always rewrites the rule, or one whose definition can't be read, is
    # not taken.
    private def serves_rule_unchanged?(path : ::String, name : ::String) : Bool
      key = {path, name}
      cached = @rule_wrapper_verdicts[key]?
      return cached unless cached.nil?
      @rule_wrapper_verdicts[key] = rule_wrapper_identity?(path, name)
    end

    private def rule_wrapper_identity?(path : ::String, name : ::String) : Bool
      target = imported_declaration(path, name)
      target ||= {path, name} unless name.includes?('.')
      return false unless target
      lines = fetch_file_lines(target[0])
      idx = find_function_def(lines, target[1]) || return false
      param = lines[idx].match(/\(\s*([A-Za-z_]\w*)/).try(&.[1]) || return false
      reassign = /^\s*(?:#{param}\s*(?:[-+*\/%@&|^]|\/\/|\*\*|>>|<<)?=(?!=)|for\s+#{param}\b|with\b.*\bas\s+#{param}\b)|\b#{param}\s*:=/
      returns = false
      nested = nil
      extract_function_body(lines, idx).each_line do |line|
        next if line.blank?
        indent = line.size - line.lstrip.size
        # A nested `def`/`class` body is another scope: its `return rule`
        # is not the wrapper's.
        next if (n = nested) && indent > n
        nested = nil
        stripped = strip_python_comment(line).strip
        if stripped.starts_with?("def ") || stripped.starts_with?("async def ") || stripped.starts_with?("class ")
          nested = indent
          next
        end
        return false if stripped.matches?(reassign)
        returns ||= stripped == "return #{param}"
      end
      returns
    rescue
      false
    end

    # Identify view assignments: view_var = ClassName.as_view('name')
    # Note: spaces are already removed from line at this point
    private def record_url_rule(fs : SourceScan, state : BlueprintScanState, call : Registration) : Nil
      line_index = call.row
      router_name = call.receiver
      return if router_name.empty?
      arg = call.argument(0, "rule") || return
      return unless arg.kind.in?("string", "concatenated_string")
      route_path = arg.literal || Helper.extract_python_string(arg.value) || return
      return if route_path.empty?
      args_str = call.args.join(",", &.text).gsub(" ", "")
      rule = arg.value if arg.value.starts_with?('f') && arg.value.gsub(/\{\{|\}\}/, "").includes?('{')
      rules = rule ? expand_rule_fields(fs, line_index, rule, router_name) : [{route_path, fs.path, router_name}]
      target = resolve_view_target(fs, args_str, line_index)
      # A view read by name resolves in this file, so its router must too.
      rules = nil if target.nil? && rules.try(&.any? { |expanded| expanded[1] != fs.path })
      unless rules
        record_add_url_rule_view(fs, state, line_index, router_name, route_path, args_str, nil)
        return
      end
      rules.each do |path, router_file, router|
        record_add_url_rule_view(fs, state, line_index, router, path, args_str, target, router_file)
      end
    end

    # Records one `add_url_rule` registration: the view class `target`
    # names, else the class or function view read from the call's text.
    private def record_add_url_rule_view(fs : SourceScan, state : BlueprintScanState, line_index : Int32,
                                         router_name : ::String, route_path : ::String, args_str : ::String,
                                         target : Tuple(::String, Int32)?, router_file : ::String = fs.path) : Nil
      if target
        record_add_url_rule_class_view(fs, line_index, router_name, route_path, "", "", args_str, target, router_file)
        return
      end
      class_name, view_name = resolve_add_url_rule_view(fs, args_str)
      if class_name.empty?
        emit_add_url_rule_function_view(fs, state, line_index, router_name, route_path, args_str)
      else
        record_add_url_rule_class_view(fs, line_index, router_name, route_path, class_name, view_name, args_str)
      end
    end

    # Resolve the view an `add_url_rule(...)` call registers, as
    # {class_name, view_name}. An empty class name means the call does not
    # register a class-based view.
    private def resolve_add_url_rule_view(fs : SourceScan, args_str : ::String) : Tuple(::String, ::String)
      class_name = ""
      view_name = ""

      # Extract view_func: try keyword form, then positional form
      # Keyword: view_func=ClassName.as_view('name') or view_func=view_var
      view_func_match = args_str.match VIEW_FUNC_AS_VIEW_RE
      if view_func_match
        class_name = view_func_match[1]
        view_name = view_func_match[2]
      else
        view_var_match = args_str.match VIEW_FUNC_VAR_RE
        if view_var_match
          view_var = view_var_match[1]
          if fs.view_assignments.has_key?(view_var)
            class_name = fs.view_assignments[view_var]
            view_name = view_var
          end
        end
      end

      # Positional: add_url_rule('/path', 'endpoint', view_var) or
      #             add_url_rule('/path', 'endpoint', Class.as_view('name'))
      # After space-stripping: '/path','endpoint',view_var
      if class_name.empty?
        positional_parts = split_add_url_rule_positional_args(args_str)

        # Flask signature: add_url_rule(rule, endpoint=None, view_func=None, ...)
        # 2nd or 3rd positional arg can be view_func
        view_arg = if positional_parts.size >= 3
                     positional_parts[2]
                   elsif positional_parts.size == 2
                     positional_parts[1]
                   else
                     ""
                   end

        unless view_arg.empty?
          as_view_match = view_arg.match /(#{PYTHON_VAR_NAME_REGEX})\.as_view\([rf]?['"]([^'"]*)['"][,)]/
          if as_view_match
            class_name = as_view_match[1]
            view_name = as_view_match[2]
          elsif fs.view_assignments.has_key?(view_arg)
            class_name = fs.view_assignments[view_arg]
            view_name = view_arg
          end
        end
      end

      {class_name, view_name}
    end

    AS_VIEW_CALL_RE = /\A(#{DOT_NATION})\.as_view\(/
    PYTHON_NAME_RE  = /\A[A-Za-z_]\w*\z/
    ROUTER_DECL_RE  = /\A[A-Za-z_]\w*\s*(?::[^=]*)?=\s*(?:[A-Za-z_]\w*\.)*(?:Flask|Blueprint)\(/

    # A rule with the file and name of the router it is served on.
    alias ExpandedRule = Tuple(::String, ::String, ::String)
    # The texts one call binds, with the file the call is in.
    alias CallRow = Tuple(Hash(::String, ::String), ::String)

    # The view class a registration's `view_func` (keyword, else the third
    # or second positional argument) names, as {file, class line}:
    # `<a.b.C>.as_view(...)`, or a name bound once in its scope (or, from a
    # top-level function, at module level) to one. The class is the one
    # declared in this file or reached through its imports; nil for
    # anything else, so a function or unresolved view keeps the reading by
    # name.
    private def resolve_view_target(fs : SourceScan, args_str : ::String, line_index : Int32) : Tuple(::String, Int32)?
      parts = split_python_call_args(args_str)
      expr = parts.find(&.starts_with?("view_func=")).try(&.lchop("view_func="))
      unless expr
        positional = parts.take_while { |part| !part.matches?(/\A#{PYTHON_VAR_NAME_REGEX}=(?!=)/) }
        expr = positional.size >= 3 ? positional[2] : positional[1]?
      end
      return unless expr
      dotted = as_view_class(expr)
      dotted ||= scoped_view_binding(fs, expr, line_index) if expr.matches?(PYTHON_NAME_RE)
      return unless dotted
      unless dotted.includes?('.')
        index = find_python_class_def(fs.lines, dotted)
        return {fs.path, index} if index >= 0
      end
      file, name = imported_declaration(fs.path, dotted) || return
      index = name.empty? ? -1 : find_python_class_def(fetch_file_lines(file), name)
      {file, index} if index >= 0
    end

    # `C` of an expression that is exactly one `C.as_view(...)` call.
    private def as_view_class(expr : ::String) : ::String?
      expr = expr.strip
      m = expr.match(AS_VIEW_CALL_RE) || return
      rest = Noir::TopLevelSplit.split(expr[m[0].size..], ')', Noir::TopLevelSplit::Rules::PYTHON)
      m[1] if rest.size == 2 && rest[1].blank?
    end

    # The class `name = C.as_view(...)` binds `name` to where it is used
    # at `line_index`: the only binding of `name` in the enclosing scope,
    # before the use, or the only module-level one when a top-level
    # function neither binds nor takes it.
    private def scoped_view_binding(fs : SourceScan, name : ::String, line_index : Int32) : ::String?
      # Checking every source line for each ordinary function view makes
      # a file of add_url_rule calls quadratic. Only as_view assignments
      # can satisfy this lookup. Candidates still need the scope checks.
      return unless fs.class_view_candidates.includes?(name)
      scope = Noir::PythonCallBindings.enclosing_scope(fs.lines, line_index, fs.docstring_flags)
      bindings = Noir::PythonCallBindings.bindings(fs.lines, name, scope, fs.docstring_flags)
      if scope && bindings.empty?
        return unless indent_of(fs.lines[scope]) == 0 && fs.lines[scope].matches?(Noir::PythonCallBindings::DEF_RE)
        return if parse_function_def(fs.lines, scope).try(&.params.any?(&.name.lchop("*").lchop("*").==(name)))
        bindings = Noir::PythonCallBindings.bindings(fs.lines, name, nil, fs.docstring_flags)
      elsif bindings.size == 1 && bindings[0] > line_index
        return
      end
      return unless bindings.size == 1
      text, _ = python_call_span(fs.lines, bindings[0], fs.lines[bindings[0]])
      rhs = text.match(/\A\s*#{name}\s*(?::[^=]*)?=(?!=)(.*)\z/m) || return
      as_view_class(rhs[1])
    end

    # The `f'...'` rule literal of an `add_url_rule(...)` call, read where
    # `extract_add_url_rule_route_path` reads the rule, when it has fields.
    # The rules an f-string `rule` on `router` at `line_index` is served
    # under: one per binding of its fields, taken from the literal-table
    # `for` loop the call sits directly in, or from every call of the
    # top-level function it sits directly in. A router that function takes
    # as a parameter is the one each of its calls passes. Nil unless every
    # field is a string and every router certain at each of those.
    private def expand_rule_fields(fs : SourceScan, line_index : Int32, rule : ::String, router : ::String) : Array(ExpandedRule)?
      fields = rule.gsub(/\{\{|\}\}/, "").scan(/\{([^{}]*)\}/).map(&.[1].strip).uniq!
      return if fields.includes?(router) || !fields.all?(&.matches?(PYTHON_NAME_RE))
      scope = Noir::PythonCallBindings.enclosing_scope(fs.lines, line_index, fs.docstring_flags)
      # The router is a parameter of the function the call runs in (an
      # enclosing function's parameter is out of reach).
      param = false
      outer = scope
      while outer
        if parse_function_def(fs.lines, outer).try(&.params.any?(&.name.==(router)))
          return unless outer == scope
          param = true
          break
        end
        outer = Noir::PythonCallBindings.enclosing_scope(fs.lines, outer, fs.docstring_flags)
      end
      rows = if loop = Noir::PythonCallBindings.loop_rows(fs.lines, line_index) { |name| python_module_table(fs.path, fs.lines, name) }
               targets, items, header = loop
               return if targets.includes?(router) || !fields.all? { |field| targets.includes?(field) }
               routers = param ? call_rows(fs, header, [router], router) : [{ {router => router}, fs.path }]
               routers.try(&.flat_map { |(bound, file)| items.map { |item| {item.merge(bound), file} } })
             else
               call_rows(fs, line_index, param ? fields + [router] : fields, param ? router : nil)
             end
      return if rows.nil? || rows.empty?
      rows.map do |(row, file)|
        bound = Noir::PythonLiteralTable.bind(rule, row) || return
        path = Noir::PythonLiteralTable.string_value(bound) || return
        param ? {path, file, row[router]} : {path, fs.path, router}
      end.uniq!
    end

    # `names` (parameters of the top-level function the statement at
    # `index` runs directly in) bound at each call of that function in the
    # scanned sources: a field to a string argument or default, or to a
    # target of the literal-table loop around the call; the `router`
    # parameter to a name `known_router?` accepts. Nil when any line
    # naming the function is not a call this can read.
    private def call_rows(fs : SourceScan, index : Int32, names : Array(::String), router : ::String?) : Array(CallRow)?
      _, def_index, header_end = Noir::PythonCallBindings.direct_block(fs.lines, index, Noir::PythonCallBindings::DEF_RE) || return
      return unless indent_of(fs.lines[def_index]) == 0
      return if Noir::PythonCallBindings.rebinds?(fs.lines, header_end + 1, index, names)
      params = parse_function_def(fs.lines, def_index).try(&.params) || return
      return if params.any? { |param| param.name.starts_with?('*') || param.name == "/" }
      return unless names.all? { |name| params.any?(&.name.==(name)) }
      helper = fs.lines[def_index].match(FUNCTION_DEF_RE).try(&.[1]) || return
      return unless find_function_def(fs.lines, helper) == def_index
      sites = python_call_sites(helper) || return
      # A module defining its own function of that name calls that one.
      shadowing = sites.compact_map { |file, _, site| file if site.definition && file != fs.path }
      rows = [] of CallRow
      sites.each do |file, lines, site|
        if site.definition
          return if file == fs.path && site.index != def_index
          next
        end
        next if site.callee == helper && shadowing.includes?(file)
        return unless (file == fs.path && site.callee == helper) || imported_declaration(file, site.callee) == {fs.path, helper}
        text, _ = python_call_span(lines, site.index, lines[site.index])
        values = Noir::PythonCallBindings.call_arguments(text, site.callee, params.map(&.name)) || return
        names.each { |name| values[name] = values[name]? || params.find(&.name.==(name)).try(&.default).presence || return }
        return if router && !values[router].matches?(PYTHON_NAME_RE)
        loop_names = names.compact_map { |name| values[name] unless name == router || Noir::PythonLiteralTable.string_value(values[name]) }
        targets, items = [] of ::String, [Hash(::String, ::String).new]
        unless loop_names.empty?
          targets, items, _ = Noir::PythonCallBindings.loop_rows(lines, site.index) { |name| python_module_table(file, lines, name) } || return
          return unless loop_names.all? { |name| targets.includes?(name) }
        end
        items.each do |item|
          bound = names.to_h { |name| {name, item[values[name]]? || values[name]} }
          return if router && !known_router?(file, site, bound[router], fs.path, router)
          rows << {bound, file}
        end
      end
      rows
    end

    # Whether the router name `name` a call at `site` in `file` passes is
    # one the helper's own `receiver` in `helper_file` already reads as
    # (the same name in that file), or, at module level, a `Flask(...)` /
    # `Blueprint(...)` bound once there or in the module it imports it from.
    private def known_router?(file : ::String, site : Noir::PythonCallBindings::Site, name : ::String,
                              helper_file : ::String, receiver : ::String) : Bool
      return true if file == helper_file && name == receiver
      return false if site.scope || !name.matches?(PYTHON_NAME_RE)
      decl_file, decl = imported_declaration(file, name) || {file, name}
      return false if decl.empty?
      lines = fetch_file_lines(decl_file)
      binds = Noir::PythonCallBindings.bindings(lines, decl, nil, Helper.docstring_line_flags(lines))
      binds.size == 1 && lines[binds[0]].matches?(ROUTER_DECL_RE)
    end

    # Split the positional arguments of an `add_url_rule(...)` call,
    # stopping at the first keyword argument.
    private def split_add_url_rule_positional_args(args_str : ::String) : Array(::String)
      # Split positional args respecting nested parentheses
      positional_parts = [] of ::String
      remaining = args_str
      while !remaining.empty?
        # Match a quoted string argument
        str_match = remaining.match /^[rf]?['"][^'"]*['"]/
        if str_match
          positional_parts << str_match[0]
          remaining = remaining[str_match[0].size..]
          remaining = remaining.lstrip(',')
          next
        end
        # Stop at keyword arguments
        break if remaining.match /^#{PYTHON_VAR_NAME_REGEX}=/
        # Match an expression, tracking paren depth to handle nested calls like .as_view('name')
        # `String#[]` walks from the start on every call for
        # non-ASCII content, so indexing `remaining` directly
        # inside this while loop was O(n^2) per segment;
        # `chars` gives O(1) random access instead.
        paren_depth = 0
        end_idx = 0
        remaining_chars = remaining.chars
        while end_idx < remaining_chars.size
          ch = remaining_chars[end_idx]
          if ch == '('
            paren_depth += 1
          elsif ch == ')'
            break if paren_depth == 0
            paren_depth -= 1
          elsif ch == ',' && paren_depth == 0
            break
          end
          end_idx += 1
        end
        if end_idx > 0
          positional_parts << remaining[0...end_idx]
          remaining = remaining[end_idx..]
          remaining = remaining.lstrip(',')
          next
        end
        break
      end
      positional_parts
    end

    # Function-view registration:
    #   app.add_url_rule("/x", "name", view_func=fn)
    #   app.add_url_rule("/x", "name", view_func=fn, methods=["GET", "POST"])
    # The class-view branch above only fires for
    # `.as_view(...)` shapes; bare function refs fell
    # through. Resolve the function body when it is in
    # this file so params/callees match decorator routes.
    private def emit_add_url_rule_function_view(fs : SourceScan, state : BlueprintScanState, line_index : Int32,
                                                router_name : ::String, route_path : ::String,
                                                args_str : ::String) : Nil
      fn_name = extract_add_url_rule_function_name(args_str)
      fn_path = fs.path
      fn_source = fs.source
      fn_lines = fs.lines
      fn_def_index = fn_name.empty? || fn_name.includes?(".") ? nil : find_function_def(fs.lines, fn_name)
      if fn_def_index.nil? && !fn_name.empty?
        import_map = (fs.import_map_cache ||= find_imported_modules(fs.base_path, fs.path, fs.source))
        if resolved = resolve_external_handler(fn_name, fs.path, import_map)
          fn_path, resolved_name = resolved
          if File.exists?(fn_path)
            fn_source = fetch_file_content(fn_path)
            fn_lines = fetch_file_lines(fn_path)
            fn_def_index = find_function_def(fn_lines, resolved_name)
          end
        end
      end

      fn_codeblock_lines = if fn_def_index && (function = python_syntax(fn_lines).function_rows[fn_def_index]?)
                             fn_lines[fn_def_index..function.end_row]
                           else
                             [] of ::String
                           end

      fn_methods = [] of ::String
      fn_methods_match = args_str.match /methods=[\[\(](.*?)[\]\)]/m
      if fn_methods_match
        fn_methods_match[1].scan(/['"]([A-Za-z]+)['"]/) do |method_match|
          method = method_match[1].upcase
          fn_methods << method if HTTP_METHODS.any? { |hm| hm.upcase == method }
        end
      end
      fn_methods << "GET" if fn_methods.empty?

      fn_methods.each do |m|
        fn_details = Details.new(PathInfo.new(fs.path, line_index + 1))
        fn_params = handler_request_params(fn_codeblock_lines, m, fn_path)
        endpoint = Endpoint.new(route_path, m, fn_params)
        endpoint.details = fn_details
        endpoint.handler = handler_at(fn_lines, fn_def_index, fn_path) if fn_def_index

        if fn_def_index && callees_needed?
          push_callees_from(
            endpoint,
            fn_codeblock_lines.join('\n'),
            fn_def_index,
            fn_path,
            definition_base_path: python_base_path_for(fn_path),
            source: fn_source,
          )
        end

        @function_views << {endpoint, router_name, fs.path}
      end
    end

    # Function views registered with `add_url_rule`, served under their
    # router's prefixes once every `register_blueprint(url_prefix=...)` (which
    # can follow the rule, or sit in another file) has been read.
    private def emit_function_view_endpoints(state : BlueprintScanState) : Nil
      @function_views.each do |endpoint, router_name, path|
        router_prefixes(state.path_api_instances, state.register_blueprint, path, router_name).each do |prefix|
          full_path = "#{prefix}#{endpoint.url}"
          full_path = "/#{full_path}" unless full_path.starts_with?("/")
          served = endpoint
          served.url = full_path
          served.params = endpoint.params.dup
          result << served
        end
      end
    end

    private def record_add_url_rule_class_view(fs : SourceScan, line_index : Int32, router_name : ::String,
                                               route_path : ::String, class_name : ::String,
                                               view_name : ::String, args_str : ::String,
                                               target : Tuple(::String, Int32)? = nil, router_file : ::String = fs.path) : Nil
      # Extract methods list
      methods = [] of ::String
      methods_match = args_str.match /methods=[\[\(](.*?)[\]\)]/m
      if methods_match
        methods_str = methods_match[1]
        methods_str.scan(/['"]([A-Za-z]+)['"]/) do |method_match|
          method = method_match[1].upcase
          methods << method if HTTP_METHODS.any? { |hm| hm.upcase == method }
        end
      end

      # Store class view registration
      class_view_info = ClassView.new(line_index, router_file, route_path, class_name, view_name, methods, target)
      @class_views[router_name] ||= [] of ClassView
      @class_views[router_name] << class_view_info
    end

    # flask_restful / flask-restx `api.add_resource(Resource,
    # "/url"[, "/url2"], endpoint=...)` (and Api-subclass wrapper
    # methods collected above). Register each URL as a class-view
    # against the api instance; the @class_views consumer below
    # then resolves the Resource class (cross-file aware) and
    # infers one endpoint per HTTP-verb method it defines.
    private def record_resource(fs : SourceScan, call : Registration) : Nil
      resource = call.args.first?.try(&.reference).try(&.split('.').last) || return
      call.args[1..].each do |arg|
        break if arg.keyword
        url = arg.literal || next
        (@class_views[call.receiver] ||= [] of ClassView) << ClassView.new(call.row, fs.path, url, resource, "", [] of ::String, nil)
      end
    end

    private def resolve_blueprint_prefixes(state : BlueprintScanState) : Nil
      resolve_family_blueprint_prefixes(state)
    end

    # An Api built on a blueprint serves under the blueprint's final prefix
    # (its `register_blueprint(url_prefix=)` one) joined with its own
    # `prefix=`; then each `add_namespace` joins the Api's prefix.
    private def resolve_api_prefixes(state : BlueprintScanState) : Nil
      state.api_hosts.each do |path, api_name, host, own_prefix|
        next unless host
        api_instances = state.path_api_instances[path]? || next
        declaration = api_instances.has_key?(host) ? {path, host} : imported_declaration(path, host)
        next unless declaration
        host_prefix = state.path_api_instances[declaration[0]]?.try(&.[declaration[1]]?) || next
        prefixes = route_prefixes(state.register_blueprint, declaration[0], declaration[1], host_prefix).map { |prefix| join_flask_paths(prefix, own_prefix) }
        api_instances[api_name] = prefixes.first
        prefixes.each { |prefix| add_registered_prefix(state.register_blueprint, path, api_name, prefix) } if prefixes.size > 1
      end
      state.namespace_mounts.each do |path, api_name, local_name, ns_path, ns_name, mount_path|
        api_prefix = state.path_api_instances[path]?.try(&.[api_name]?) || next
        resolved = if mount_path
                     joined = File.join(api_prefix, mount_path)
                     joined.starts_with?("/") ? joined : "/#{joined}"
                   else
                     extract_namespace_prefix(get_parser(path), local_name, api_prefix)
                   end
        state.namespace_prefixes[{ns_path, ns_name}] = resolved
        state.path_api_instances[path][ns_name] = resolved if ns_path == path
      end
    end

    # Werkzeug properties with a single, well-defined header source.
    HEADER_PROPERTIES = {
      "authorization" => "Authorization", "user_agent" => "User-Agent",
      "accept_mimetypes" => "Accept", "accept_languages" => "Accept-Language",
      "accept_encodings" => "Accept-Encoding", "accept_charsets" => "Accept-Charset",
      "cache_control" => "Cache-Control", "pragma" => "Pragma",
      "if_match" => "If-Match", "if_none_match" => "If-None-Match",
      "if_modified_since" => "If-Modified-Since", "if_unmodified_since" => "If-Unmodified-Since",
      "if_range" => "If-Range", "range" => "Range", "referrer" => "Referer",
      "content_type" => "Content-Type", "mimetype" => "Content-Type", "mimetype_params" => "Content-Type",
      "content_encoding" => "Content-Encoding", "content_md5" => "Content-MD5",
      "date" => "Date", "max_forwards" => "Max-Forwards", "origin" => "Origin",
      "access_control_request_headers" => "Access-Control-Request-Headers",
      "access_control_request_method" => "Access-Control-Request-Method",
    }

    private NO_HANDLER_LINES = [] of ::String

    # Reuse the module's event slice. A method guard, nested definition,
    # constructor, form or parser needs the full handler pipeline instead.
    private def direct_request_fields(syntax : Noir::PythonSourceIndex, row : Int32, body : ::String, path : ::String)
      events = syntax.function_events(row) || return
      return if body.includes?("request.method")
      sites = nil.as(Set(Int32)?)
      computed = false
      events.each do |event|
        case event.kind
        when .definition?
          return
        when .key_read?
          computed = true
        when .call?
          call = syntax.calls[event.index]
          return if call.name.in?("dict", "parse_args", "type") || call.name[0]?.try(&.uppercase?) ||
                    call.args[1]?.try(&.strings) || call.argument(0, "formdata").try(&.value) == "request.form"
          if call.scope == row && helper_target(path, call, syntax)
            (sites ||= Set(Int32).new) << event.index
          end
        end
      end
      unless computed || sites
        return Noir::PythonRequestFields.extract(syntax, "request", REQUEST_ATTRIBUTES, events: events, root_scope: row, header_properties: HEADER_PROPERTIES)
      end
      calls = Noir::PythonRequestFields::HelperCalls.new if sites
      fields = Noir::PythonRequestFields.extract(syntax, "request", REQUEST_ATTRIBUTES,
        events: events, root_scope: row, helper_calls: calls, helper_sites: sites,
        header_properties: HEADER_PROPERTIES, mapping_returns: mapping_returns(syntax, path, sites),
        constants: key_constants(path), key_functions: ->(name : ::String) { key_helper(path, name) })
      reached = calls || return fields
      return fields if reached.empty?
      # Nested helpers can have method guards even when this handler has none.
      ->(verb : ::String) do
        params = fields.map { |name, type| Param.new(name, "", type) }
        follow_helpers(syntax, path, verb, 0, Set(HelperVisit).new, params, reached)
        params
      end
    end

    # Emit endpoints for the `@<router>.route(...)`-style decorators
    # collected into `@routes` during the file walk.
    private def emit_route_endpoints(state : BlueprintScanState) : Nil
      # Iterate through the routes and extract endpoints
      @routes.each do |router_name, router_info_list|
        router_info_list.each do |router_info|
          line_index, path, route_path = router_info.line, router_info.path, router_info.url
          extra_params = router_info.methods
          lines = fetch_file_lines(path)
          class_def_index = router_info.definition
          # With the definition on the very next line there is no room
          # for an intervening @api.expect decorator.
          class_params = extract_params_from_decorator(path, lines, line_index).first if class_def_index > line_index + 1
          syntax = python_syntax(lines)
          api_instances = state.path_api_instances[path]
          prefixes = nil
          if api_instances.has_key?(router_name)
            prefix = api_instances[router_name]
            prefixes = route_prefixes(state.register_blueprint, path, router_name, prefix)
          elsif namespace_prefix = state.namespace_prefixes[{path, router_name}]? ||
                                   imported_declaration(path, router_name).try { |declaration| state.namespace_prefixes[declaration]? }
            # flask-restx namespace whose `add_namespace(...)` (with the
            # blueprint url_prefix) was resolved in a different file.
            prefix = namespace_prefix
          elsif prefixes = imported_router_prefixes(state.path_api_instances, state.register_blueprint, path, router_name)
            prefix = prefixes.first
          else
            parser = get_parser(path)
            prefix = extract_namespace_prefix(parser, router_name, "")
          end

          is_class_router = syntax.class_rows.has_key?(class_def_index)
          members = if is_class_router
                      syntax.methods_by_scope[class_def_index]? || next
                    else
                      {syntax.function_rows[class_def_index]? || next}
                    end
          members.each do |member|
            _class_def_index = member.row
            function_name = member.name.downcase
            http_verb = HTTP_METHODS.includes?(function_name) ? function_name : nil
            expect_params = class_params

            if is_class_router
              # A class router is a flask-restx `Resource` / Flask
              # `MethodView`: each HTTP-verb-named method IS a distinct
              # endpoint verb (def get -> GET, def delete -> DELETE).
              # Non-verb methods are helpers — skip them so they don't
              # emit a phantom GET. Previously the decorator's default
              # `methods=['GET']` (`.route` has no explicit verb)
              # overrode the per-method verb in `get_endpoints`, so a
              # Resource with get+post+delete collapsed to a single GET.
              next unless http_verb

              # Replace the class expect params with the function expect params
              def_expect_params, _ = extract_params_from_decorator(path, lines, _class_def_index, :up)
              unless def_expect_params.empty?
                expect_params = def_expect_params
              end
            end

            direct_fields = direct_request_fields(syntax, member.row, member.body, path)
            collect_callees = callees_needed?
            codeblock_lines = direct_fields && !collect_callees ? NO_HANDLER_LINES : lines[member.row..member.end_row]
            codeblock = codeblock_lines.join('\n') if collect_callees

            # Get the HTTP method from the function name when it is not specified in the route decorator
            method = http_verb ? http_verb.upcase : "GET"
            # For class routers the per-method verb is authoritative; the
            # decorator's synthesized `methods=['GET']` default must not
            # override it (function routers still honour `methods=`).
            method_extra_params = is_class_router ? [method] : extra_params
            endpoints = if prefixes && prefixes.size > 1
                          prefixes.flat_map { |p| get_endpoints(method, route_path, method_extra_params, codeblock_lines, p, path, direct_fields: direct_fields) }
                        else
                          get_endpoints(method, route_path, method_extra_params, codeblock_lines, prefix, path, direct_fields: direct_fields)
                        end
            endpoints.each do |endpoint|
              details = Details.new(PathInfo.new(path, line_index + 1))
              endpoint.details = details
              endpoint.handler = handler_at(lines, _class_def_index, path)

              push_callees_from(
                endpoint,
                codeblock,
                _class_def_index,
                path,
                definition_base_path: python_base_path_for(path),
                source: fetch_file_content(path),
              ) if codeblock

              # Add expect params as endpoint params
              if expect_params
                expect_params.each do |param|
                  # Change the param type to form if the endpoint method is POST
                  if endpoint.method == "GET"
                    endpoint.push_param(Param.new(param.name, param.value, "query"))
                  else
                    endpoint.push_param(Param.new(param.name, param.value, "form"))
                  end
                end
              end
              result << endpoint
            end
          end
        end
      end
    end

    # Emit endpoints for the class-based views registered into
    # `@class_views` by `add_url_rule(...)` / `add_resource(...)`.
    private def emit_class_view_endpoints(state : BlueprintScanState) : Nil
      # Process class-based views from add_url_rule() / add_resource()
      # registrations. The import-map fallback below resolves the same
      # file repeatedly (e.g. redash registers 60+ resources from one
      # module), so memoise the per-file import map.
      import_map_by_path = Hash(::String, Hash(::String, Tuple(::String, Int32))).new
      @class_views.each do |router_name, class_view_list|
        class_view_list.each do |class_view_info|
          _, path, route_path, class_name, _, methods, target = class_view_info

          prefixes = router_prefixes(state.path_api_instances, state.register_blueprint, path, router_name)

          # Try to use parser to find class definition, otherwise assume same file
          class_file = path
          parser = get_parser(path)
          if target
            class_file = target[0]
          elsif parser.@global_variables.has_key?(class_name)
            gv = parser.@global_variables[class_name]
            class_file = gv.path
          end

          class_lines = fetch_file_lines(class_file)
          class_def_index = target ? target[1] : find_python_class_def(class_lines, class_name)

          # Parser globals only track assignments (not `class`/`def`
          # definitions), so an imported Resource/view class
          # (`from app.resources import Foo`) is invisible to
          # @global_variables and the assumed file is wrong. Resolve the
          # defining module through the import map and re-scan there.
          if class_def_index == -1
            import_map = import_map_by_path[path] ||= find_imported_modules(python_base_path_for(path), path)
            if (import_info = import_map[class_name]?) && !import_info[0].empty? && File.exists?(import_info[0])
              class_file = import_info[0]
              class_lines = fetch_file_lines(class_file)
              class_def_index = find_python_class_def(class_lines, class_name)
            end
          end

          next if class_def_index == -1

          chain = class_view_chain(class_file, class_lines, class_def_index)
          dispatcher = own_dispatcher(chain)

          # Flask's `methods` attribute, inherited like any other; else a
          # `View` with its own `dispatch_request` serves GET, and a
          # `MethodView`/`Resource` the verbs its MRO defines.
          if methods.empty?
            chain.each do |link|
              declared = extract_class_declared_methods(link.lines, link.def_index, link.indent)
              unless declared.empty?
                methods.concat(declared)
                break
              end
            end
          end
          if methods.empty? && dispatcher.nil?
            chain.each do |link|
              i = link.def_index + 1
              while i < link.lines.size
                infer_match = link.lines[i].match /(\s*)(async\s+)?def\s+([a-zA-Z_][a-zA-Z0-9_]*)\s*\(/
                if infer_match && infer_match[1].size > link.indent
                  method_name = infer_match[3]
                  inferred_method = HTTP_METHODS.find { |m| m.downcase == method_name.downcase }
                  methods << inferred_method.upcase if inferred_method
                end
                # Stop if we hit another class at same or higher level
                class_match = link.lines[i].match /(\s*)class\s+/
                break if class_match && class_match[1].size <= link.indent
                i += 1
              end
            end
          end
          # Default to GET if no HTTP methods inferred (matches Flask behavior)
          methods << "GET" if methods.empty?

          # Process each declared method
          methods.uniq.each do |http_method|
            method_name = http_method.downcase

            # The project `dispatch_request` serves every method; else the
            # first class in the MRO defining the verb.
            method_link, method_def_index = dispatcher || {chain[0], -1}
            if dispatcher.nil?
              chain.each do |link|
                method_def_index = find_class_method_def(link.lines, link.def_index, link.indent, method_name)
                if method_def_index != -1
                  method_link = link
                  break
                end
              end
            end
            next if method_def_index == -1
            method_file, method_lines = method_link.file, method_link.lines

            # Parse method code block
            codeblock = parse_code_block(method_lines[method_def_index..])
            next if codeblock.nil?
            codeblock_lines = codeblock.split("\n")

            # Extract parameters from method body
            params = handler_request_params(codeblock_lines, http_method, method_file)

            prefixes.each do |route_prefix|
              # Generate endpoint with parameters
              route_url = "#{route_prefix}#{route_path}"
              route_url = "/#{route_url}" unless route_url.starts_with?("/")
              route_url = route_url.gsub("//", "/")

              details = Details.new(PathInfo.new(method_file, method_def_index + 1))
              # An inherited method: the registered class is where its
              # `decorators` resolve, so the auth tagger reads it from here.
              details.add_path(PathInfo.new(class_file, class_def_index + 1)) unless method_link.file == class_file && method_link.def_index == class_def_index
              endpoint = Endpoint.new(route_url, http_method, params.dup)
              endpoint.details = details
              endpoint.handler = handler_at(method_lines, method_def_index, method_file)

              push_callees_from(
                endpoint,
                codeblock,
                method_def_index,
                method_file,
                definition_base_path: python_base_path_for(method_file),
                source: fetch_file_content(method_file),
              )

              result << endpoint
            end
          end
        end
      end
    end

    # A class in the base chain of a class view: its file, lines, `class`
    # line and indent.
    private record ClassLink, file : ::String, lines : Array(::String), def_index : Int32, indent : Int32

    # The class at `def_index` followed by the project classes it inherits
    # from, in Python's method resolution order (C3). Flask's `MethodView`
    # and flask-restful's `Resource` dispatch to `getattr(self, verb)`, so
    # a verb method a base class defines (redash's
    # `BaseQueryListResource.get`) serves every subclass that doesn't
    # override it. Bases outside the project (`Resource` itself) are left
    # out.
    private def class_view_chain(file : ::String, lines : Array(::String), def_index : Int32) : Array(ClassLink)
      Noir::PythonMRO.linearize({file, def_index}) { |node| class_view_bases(node[0], node[1]) }.map do |node|
        node_lines = fetch_file_lines(node[0])
        ClassLink.new(node[0], node_lines, node[1], node_lines[node[1]].size - node_lines[node[1]].lstrip.size)
      end
    end

    # `{file, class line}` of each project class the class at `def_index`
    # in `file` names as a base, in order.
    private def class_view_bases(file : ::String, def_index : Int32) : Array(Tuple(::String, Int32))
      bases = [] of Tuple(::String, Int32)
      lines = fetch_file_lines(file)
      header, _ = python_class_header(lines, def_index)
      open = header.index('(') || return bases
      close = header.rindex(')') || return bases
      return bases if close <= open
      split_python_call_args(header[(open + 1)...close]).each do |raw|
        base = raw.strip.split('[', 2)[0].strip
        next unless base.matches?(/^[A-Za-z_][\w.]*$/)
        target = base.includes?('.') || find_python_class_def(lines, base) == -1 ? imported_declaration(file, base) : {file, base}
        next unless target
        base_index = find_python_class_def(fetch_file_lines(target[0]), target[1])
        bases << {target[0], base_index} if base_index >= 0
      end
      bases
    end

    # The `dispatch_request` the class's MRO resolves to in project code,
    # as `{link, def index}`, unless it hands the request back to the
    # framework's per-verb dispatch (`super().dispatch_request(...)`,
    # `getattr(self, ...)`) as redash's `BaseResource` does. Flask's `View`
    # serves every method through it; verbs then don't apply.
    private def own_dispatcher(chain : Array(ClassLink)) : Tuple(ClassLink, Int32)?
      chain.each do |link|
        idx = find_class_method_def(link.lines, link.def_index, link.indent, "dispatch_request")
        next if idx == -1
        body = extract_function_body(link.lines, idx)
        return if body.matches?(/\bsuper\b[^\n]*\.dispatch_request\s*\(|\bgetattr\s*\(\s*self\b/)
        return {link, idx}
      end
      nil
    end

    private def find_class_method_def(class_lines : Array(::String), class_def_index : Int32, class_indent : Int32, method_name : ::String) : Int32
      i = class_def_index + 1
      while i < class_lines.size
        method_match = class_lines[i].match /(\s*)(async\s+)?def\s+#{Regex.escape(method_name)}\s*\(/
        if method_match
          method_indent = method_match[1].size
          return i if method_indent > class_indent
        end

        class_match = class_lines[i].match /(\s*)class\s+/
        break if class_match && class_match[1].size <= class_indent

        i += 1
      end

      -1
    end

    # Decorator-based Python web frameworks whose route syntax is
    # indistinguishable from Flask's at the line level — `@app.get("/x")`,
    # `@api.post("/x")`. A file that imports one of these and never mentions
    # flask belongs to that framework's analyzer. `ninja` (Django Ninja),
    # `bottle` and `aiohttp` were missing from the list, so the Flask analyzer
    # claimed their handler files and relabelled the routes `python_flask`
    # with Flask-shaped (usually empty) params.
    COMPETING_FRAMEWORK_IMPORT_RE =
      /^\s*(?:from|import)\s+(?:fastapi|sanic|litestar|starlette|quart|robyn|ninja|bottle|aiohttp|falcon|pyramid|tornado)\b/m

    # `analyze_flask_source`'s tree-sitter pre-pass is pure and memoized
    # (`extract_decorations_and_blueprints`), so it runs here for every file
    # the pass will reach, on `Noir::WorkerThreads`; the sequential pass then
    # takes the parse from the memo instead of doing it on the analyzer's
    # own fiber, and its output and order are unchanged.
    # Warm at most half the cache capacity to limit eviction before use. Parse remaining files on
    # demand.
    private def prefetch_flask_parses(paths : Array(::String)) : Nil
      sources = [] of ::String
      paths.each do |path|
        break if sources.size >= Noir::ExtractionResultCache::DEFAULT_MAX_ENTRIES // 2
        begin
          content = fetch_file_content(path)
          sources << content if flask_relevant_file?(path, content) && !flask_appbuilder_only_source?(content)
        rescue
          # The pass reads and reports this file itself.
        end
      end
      Noir::WorkerThreads.map(sources) do |source|
        Noir::TreeSitterPythonRouteExtractor.extract_decorations_and_blueprints(source, ["flask"], rule_wrappers: true)
        nil
      end
    end

    # `flask_relevant_source?`, decided once per file for the prefetch and
    # every base's pass.
    @flask_relevance = Hash(::String, Bool).new

    private def flask_relevant_file?(path : ::String, source : ::String) : Bool
      @flask_relevance.fetch(path) { @flask_relevance[path] = flask_relevant_source?(source) }
    end

    private def flask_relevant_source?(source : ::String) : Bool
      # Strip # comments (to EOL) before relevance heuristics. This prevents
      # explanatory comments (in fixtures, docs, or real code) that mention
      # framework names from causing mis-attribution. E.g. a FastAPI file
      # whose comment says "flask" would otherwise bypass the competing-import
      # guard and emit duplicate routes under python_flask tech (which then
      # wins dedup non-deterministically depending on fiber completion order).
      clean = source.gsub(/#.*?(?:\n|\z)/m, "\n")

      return true if clean.matches?(/^\s*(?:from|import)\s+flask(?:\b|[._])/m)
      return true if clean.includes?("@expose(")
      # fastopenapi's Flask router declaration (`console_router = FlaskRouter()`).
      return true if clean.matches?(/\bFlaskRouter\s*\(/)
      # A file that imports a competing decorator-based framework (and
      # never mentions flask) is NOT Flask — its `@app.get`/`@router.post`
      # decorators belong to that framework's analyzer. Without this
      # guard, in any repo where the Flask detector fires (e.g. a sibling
      # Flask example), the Flask analyzer ALSO claimed FastAPI / Sanic /
      # Litestar / Starlette / Quart / Robyn handler files and mislabeled
      # their routes `python_flask` with Flask-style (usually empty)
      # params. The route's real owner still emits it correctly, so this
      # only drops the duplicate mislabel (jupyterhub examples/service-
      # fastapi was reported as python_flask).
      return false if clean.matches?(COMPETING_FRAMEWORK_IMPORT_RE)
      return true if clean.matches?(ROUTE_DECORATOR_RE)
      return true if clean.matches?(ROUTE_REGISTRAR_RE)

      false
    end

    private def flask_appbuilder_only_source?(source : ::String) : Bool
      return false unless source.includes?("@expose(")

      clean = source.gsub(/#.*?(?:\n|\z)/m, "\n")
      return false if clean.matches?(/\b(?:Flask|Blueprint|Api|Namespace)\s*\(/)
      return false if clean.matches?(ROUTE_DECORATOR_RE)
      return false if clean.matches?(ROUTE_REGISTRAR_RE)

      true
    end

    # Flask-AppBuilder composes a URL from a class-level base and the
    # method-level `@expose(...)` suffix; reading only the suffix reports
    # `/data` where the route is `/api/v1/chart/data`. The base is
    # (`flask_appbuilder/baseviews.py:281`, `api/__init__.py:562`):
    #
    #   BaseView subclass : `route_base`, else "/" + class_name.lower()
    #   BaseApi subclass  : `route_base`, else "/api/<version>/<resource_name>",
    #                       with resource_name defaulting to class_name.lower()
    #                       and version defaulting to "v1"
    #
    # `route_base` and `resource_name` are separate knobs: `route_base` wins
    # outright and is NOT prefixed with `/api/<version>/`, while
    # `resource_name` only fills the last segment of the API default. Both
    # are ordinary class attributes, so a subclass inherits them —
    # Superset's `ChartDataRestApi(ChartRestApi)` takes `resource_name =
    # "chart"` from a base class in another file.
    #
    # The chain therefore has to be walked, and it has to terminate
    # somewhere: this table is the terminator, holding every
    # Flask-AppBuilder class that can serve as a base together with the
    # attributes FAB itself sets on it. `IndexView`/`AuthView`/`UtilView`
    # pin `route_base = ""` (so `SupersetIndexView` really is mounted at
    # `/`, not `/supersetindexview`), and the security APIs pin resource
    # names that no application source spells out (`GroupApi` ->
    # `security/groups`). Generated from Flask-AppBuilder 5.2.2, plus
    # `BaseModelApi`, which 3.4.x and 4.5.x carry and 5.2.2 dropped; every
    # value here is identical across those three releases.
    #
    # Tuple shape: {kind, route_base, resource_name, version}. `nil` means
    # "not set at this level, keep walking".
    FAB_API_KIND  = "api"
    FAB_VIEW_KIND = "view"

    FAB_BUILTIN_CLASSES = {
      "ApiKeyApi"                  => {FAB_API_KIND, nil, "security/api_keys", "v1"},
      "AuthDBView"                 => {FAB_VIEW_KIND, "", nil, nil},
      "AuthLDAPView"               => {FAB_VIEW_KIND, "", nil, nil},
      "AuthOAuthView"              => {FAB_VIEW_KIND, "", nil, nil},
      "AuthRemoteUserView"         => {FAB_VIEW_KIND, "", nil, nil},
      "AuthSAMLView"               => {FAB_VIEW_KIND, "", nil, nil},
      "AuthView"                   => {FAB_VIEW_KIND, "", nil, nil},
      "BaseApi"                    => {FAB_API_KIND, nil, nil, "v1"},
      "BaseCRUDView"               => {FAB_VIEW_KIND, nil, nil, nil},
      "BaseChartView"              => {FAB_VIEW_KIND, nil, nil, nil},
      "BaseFormView"               => {FAB_VIEW_KIND, nil, nil, nil},
      "BaseModelApi"               => {FAB_API_KIND, nil, nil, "v1"},
      "BaseModelView"              => {FAB_VIEW_KIND, nil, nil, nil},
      "BaseRegisterUser"           => {FAB_VIEW_KIND, "/register", nil, nil},
      "BaseSimpleDirectChartView"  => {FAB_VIEW_KIND, nil, nil, nil},
      "BaseSimpleGroupByChartView" => {FAB_VIEW_KIND, nil, nil, nil},
      "BaseView"                   => {FAB_VIEW_KIND, nil, nil, nil},
      "ChartView"                  => {FAB_VIEW_KIND, nil, nil, nil},
      "CompactCRUDMixin"           => {FAB_VIEW_KIND, nil, nil, nil},
      "DirectByChartView"          => {FAB_VIEW_KIND, nil, nil, nil},
      "DirectChartView"            => {FAB_VIEW_KIND, nil, nil, nil},
      "GroupApi"                   => {FAB_API_KIND, nil, "security/groups", "v1"},
      "GroupByChartView"           => {FAB_VIEW_KIND, nil, nil, nil},
      "IndexView"                  => {FAB_VIEW_KIND, "", nil, nil},
      "LocaleView"                 => {FAB_VIEW_KIND, "/lang", nil, nil},
      "MasterDetailView"           => {FAB_VIEW_KIND, nil, nil, nil},
      "MenuApi"                    => {FAB_API_KIND, nil, "menu", "v1"},
      "ModelRestApi"               => {FAB_API_KIND, nil, nil, "v1"},
      "ModelView"                  => {FAB_VIEW_KIND, nil, nil, nil},
      "MultipleView"               => {FAB_VIEW_KIND, nil, nil, nil},
      "OpenApi"                    => {FAB_API_KIND, "/api", nil, "v1"},
      "PermissionApi"              => {FAB_API_KIND, nil, "security/permissions", "v1"},
      "PermissionModelView"        => {FAB_VIEW_KIND, "/permissions", nil, nil},
      "PermissionViewMenuApi"      => {FAB_API_KIND, nil, "security/permissions-resources", "v1"},
      "PermissionViewModelView"    => {FAB_VIEW_KIND, "/permissionviews", nil, nil},
      "PublicFormView"             => {FAB_VIEW_KIND, nil, nil, nil},
      "RegisterUserDBView"         => {FAB_VIEW_KIND, "/register", nil, nil},
      "RegisterUserModelView"      => {FAB_VIEW_KIND, "/registeruser", nil, nil},
      "RegisterUserOAuthView"      => {FAB_VIEW_KIND, "/register", nil, nil},
      "ResetMyPasswordView"        => {FAB_VIEW_KIND, "/resetmypassword", nil, nil},
      "ResetPasswordView"          => {FAB_VIEW_KIND, "/resetpassword", nil, nil},
      "RoleApi"                    => {FAB_API_KIND, nil, "security/roles", "v1"},
      "RoleModelView"              => {FAB_VIEW_KIND, "/roles", nil, nil},
      "SecurityApi"                => {FAB_API_KIND, nil, "security", "v1"},
      "SimpleFormView"             => {FAB_VIEW_KIND, nil, nil, nil},
      "SwaggerView"                => {FAB_VIEW_KIND, "/swagger", nil, nil},
      "TimeChartView"              => {FAB_VIEW_KIND, nil, nil, nil},
      "UserApi"                    => {FAB_API_KIND, nil, "security/users", "v1"},
      "UserDBModelView"            => {FAB_VIEW_KIND, "/users", nil, nil},
      "UserGroupModelView"         => {FAB_VIEW_KIND, "/groups", nil, nil},
      "UserInfoEditView"           => {FAB_VIEW_KIND, nil, nil, nil},
      "UserLDAPModelView"          => {FAB_VIEW_KIND, "/users", nil, nil},
      "UserModelView"              => {FAB_VIEW_KIND, "/users", nil, nil},
      "UserOAuthModelView"         => {FAB_VIEW_KIND, "/users", nil, nil},
      "UserRemoteUserModelView"    => {FAB_VIEW_KIND, "/users", nil, nil},
      "UserSAMLModelView"          => {FAB_VIEW_KIND, "/users", nil, nil},
      "UserStatsChartView"         => {FAB_VIEW_KIND, nil, nil, nil},
      "UtilView"                   => {FAB_VIEW_KIND, "", nil, nil},
      "ViewMenuApi"                => {FAB_API_KIND, nil, "security/resources", "v1"},
      "ViewMenuModelView"          => {FAB_VIEW_KIND, "/viewmenus", nil, nil},
    }

    # The routes `ModelRestApi` serves on its own, by the method name
    # `include_route_methods` / `exclude_route_methods` select them with
    # (`flask_appbuilder/api/__init__.py`).
    FAB_MODEL_REST_ROUTES = [
      {"get_list", "GET", "/"},
      {"post", "POST", "/"},
      {"get", "GET", "/<pk>"},
      {"put", "PUT", "/<pk>"},
      {"delete", "DELETE", "/<pk>"},
      {"info", "GET", "/_info"},
    ]

    # The `@permission_name` FAB gives each of them where it differs from
    # the method's name.
    FAB_MODEL_REST_PERMISSIONS = {"get_list" => "get"}

    # Route-method sets as Superset's `RouteMethod` spells them; any other
    # `RouteMethod.NAME` is the lowercased name.
    FAB_ROUTE_METHOD_SETS = {
      "REST_MODEL_VIEW_CRUD_SET" => %w[delete get get_list post put info],
      "CRUD_SET"                 => %w[add list edit delete action_post show],
      "RELATED_VIEW_SET"         => %w[add list edit delete],
      "API_SET"                  => %w[api_create api_delete api_get api_read api_update],
      "IMPORT"                   => %w[import_],
    }
    FAB_ROUTE_METHODS_ATTR_RE = /^(include_route_methods|exclude_route_methods)\s*(?::[^=]+)?=\s*(.+)$/m
    # `appbuilder.add_api(X)` / `add_view(X, ...)`, and an Airflow plugin's
    # `appbuilder_views = [{"view": X()}]`.
    FAB_REGISTER_RE = /\.add_(?:api|view|view_no_menu)\s*\(\s*([A-Za-z_][\w.]*)|['"]view['"]\s*:\s*([A-Za-z_][\w.]*)/

    # `from flask_appbuilder[.x] import A, B as C` / `import flask_appbuilder`.
    # The import graph resolves names to files inside the scanned project, so
    # a third-party base class never resolves through it; this maps the local
    # name back to the Flask-AppBuilder name that `FAB_BUILTIN_CLASSES` keys on
    # (`BaseView as AppBuilderBaseView`, the Airflow-plugin spelling).
    FAB_FROM_IMPORT_RE = /^\s*from\s+flask_appbuilder(?:\.[A-Za-z0-9_.]+)?\s+import\s+(.+)$/

    # `class Foo(Bar, Baz):` — the base list is optional (`class Foo:`).
    FAB_CLASS_DEF_RE = /^class\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:\(([^)]*)\))?\s*:/

    # One `@expose(...)`-decorated handler.
    private record FabExpose,
      route_path : ::String,
      methods : Array(::String),
      line_index : Int32,
      handler : ::String?,
      rison : Bool

    # One `class Foo(Bar):` declaration that may take part in a
    # Flask-AppBuilder route chain. Collected for every class in a
    # FAB-relevant file, not just the ones carrying `@expose` — the class
    # that pins `route_base` is often a base with no routes of its own
    # (Superset's `BaseSupersetView`).
    private record FabClassDecl,
      path : ::String,
      base_path : ::String,
      name : ::String,
      bases : Array(::String),
      route_base : ::String?,
      resource_name : ::String?,
      version : ::String?,
      exposes : Array(FabExpose),
      line_index : Int32,
      include_methods : Array(::String)?,
      exclude_methods : Array(::String)?

    # Everything phase two needs about Flask-AppBuilder classes: the
    # declarations themselves, an index by class name, and the per-file
    # `flask_appbuilder` import aliases.
    private class FabState
      getter decls = [] of FabClassDecl
      getter by_name = Hash(::String, Array(FabClassDecl)).new
      getter aliases = Hash(::String, Hash(::String, ::String)).new
      getter import_maps = Hash(::String, Hash(::String, Tuple(::String, Int32))).new
      getter collected = Set(::String).new
      # Class names handed to `add_api` / `add_view` / `add_view_no_menu`,
      # with `{file, base path}` of each registering file.
      getter registered = Set(::String).new
      getter registrations = [] of Tuple(::String, ::String, ::String)

      def add(decl : FabClassDecl) : Nil
        @decls << decl
        (@by_name[decl.name] ||= [] of FabClassDecl) << decl
      end
    end

    # The file walk collects the files that can DECLARE a Flask-AppBuilder
    # route or name the library directly. Intermediate bases are picked up
    # on demand in phase two (`resolve_flask_appbuilder_base`): Superset's
    # `TemporaryCacheRestApi` sits between a route class and `BaseApi` and
    # mentions neither `@expose` nor `flask_appbuilder`, so a source-text
    # gate alone loses every route below it.
    private def flask_appbuilder_relevant_source?(source : ::String) : Bool
      source.includes?("@expose(") || source.includes?("flask_appbuilder")
    end

    # Collect `path` into `fab` if it has not been collected already.
    private def ensure_flask_appbuilder_file(path : ::String, base_path : ::String, fab : FabState) : Nil
      return if fab.collected.includes?(path)
      return unless File.exists?(path)
      collect_flask_appbuilder_classes(path, base_path, fetch_file_content(path), fab, force: true)
    end

    # Phase one: record this file's class declarations (bases, the three
    # route attributes, and any `@expose` handlers) into `fab`. Nothing is
    # emitted here — the base a class inherits its `resource_name` from may
    # live in a file the walk has not reached yet.
    private def collect_flask_appbuilder_classes(path : ::String, base_path : ::String,
                                                 source : ::String, fab : FabState,
                                                 force : Bool = false) : Nil
      return if fab.collected.includes?(path)
      if source.includes?(".add_") || source.includes?("view")
        source.scan(FAB_REGISTER_RE) do |m|
          name = (m[1]? || m[2]).split('.').last
          fab.registered << name
          fab.registrations << {name, path, base_path}
        end
      end
      return unless force || flask_appbuilder_relevant_source?(source)
      fab.collected << path

      if aliases = flask_appbuilder_import_aliases(source)
        fab.aliases[path] = aliases
      end
      rison_handlers = fab_rison_handlers(source) if source.includes?("rison") && source.includes?("@expose")

      lines = source.split("\n")
      docstring = Helper.docstring_line_flags(lines)

      class_name : ::String? = nil
      class_indent = 0
      body_indent : Int32? = nil
      bases = [] of ::String
      route_base : ::String? = nil
      resource_name : ::String? = nil
      version : ::String? = nil
      exposes = [] of FabExpose
      class_line = 0
      include_methods : Array(::String)? = nil
      exclude_methods : Array(::String)? = nil

      flush = -> do
        if name = class_name
          fab.add(FabClassDecl.new(path, base_path, name, bases, route_base, resource_name, version, exposes,
            class_line, include_methods, exclude_methods))
        end
        class_name = nil
        body_indent = nil
        bases = [] of ::String
        route_base = nil
        resource_name = nil
        version = nil
        exposes = [] of FabExpose
        include_methods = nil
        exclude_methods = nil
      end

      skip_until = -1
      lines.each_with_index do |line, index|
        next if index <= skip_until
        next if docstring[index]
        stripped = line.lstrip
        next if stripped.starts_with?("#")
        indent = line.size - stripped.size

        if stripped.starts_with?("class ")
          header, header_end = python_class_header(lines, index)
          if class_match = header.match(FAB_CLASS_DEF_RE)
            flush.call
            class_name = class_match[1]
            class_indent = indent
            class_line = index
            bases = parse_python_base_classes(class_match[2]?)
            skip_until = header_end
            next
          end
        end

        next unless class_name

        if !stripped.empty? && indent <= class_indent && !stripped.starts_with?("@")
          flush.call
          next
        end

        # Class-body attributes only: anything more deeply indented than the
        # first body line belongs to a method, not to the class.
        current_body_indent = (body_indent ||= indent)

        if indent == current_body_indent
          if attr_match = stripped.match(/^(route_base|resource_name|version)\s*=\s*[rf]?['"]([^'"]*)['"]/)
            case attr_match[1]
            when "route_base"    then route_base = attr_match[2]
            when "resource_name" then resource_name = attr_match[2]
            when "version"       then version = attr_match[2]
            end
            next
          end
          if stripped.includes?("_route_methods") && (methods_match = stripped.match(FAB_ROUTE_METHODS_ATTR_RE))
            names = fab_route_method_names(collect_python_value(lines, index, methods_match[2]))
            methods_match[1] == "include_route_methods" ? (include_methods = names) : (exclude_methods = names)
            next
          end
        end

        next unless stripped.starts_with?("@expose")

        expose_call = python_paren_delta(line) > 0 ? join_until_python_call_closes(lines, index, line) : line
        next unless expose = parse_flask_appbuilder_expose_call(expose_call)

        def_index = find_def_line(lines, index)
        handler = def_index.try { |row| lines[row].match(/def\s+([A-Za-z_]\w*)/).try(&.[1]) }
        rison = def_index && rison_handlers.try(&.includes?(def_index))
        exposes << FabExpose.new(expose[0], expose[1], index, handler, !!rison)
      end

      flush.call
    end

    # Flask-AppBuilder's @rison(schema) reads request.args["q"]. Match
    # actual decorator calls on the definition, including a multiline
    # import or an alias, before inherited exposes are expanded.
    private def fab_rison_handlers(source : ::String) : Set(Int32)
      syntax = Noir::PythonSourceIndex.parse(source)
      names = Hash(::String, Int32).new
      syntax.imports.each do |item|
        next if item.scope
        case item.target
        when "flask_appbuilder.api.rison" then names[item.name] = item.row
        when "flask_appbuilder.api"       then names["#{item.name}.rison"] = item.row
        when "flask_appbuilder"           then names["#{item.name}.api.rison"] = item.row
        end
      end
      rows = Set(Int32).new
      return rows if names.empty?
      # Do not follow an import past a rebinding at module scope.
      bindings = Hash(::String, Array(Int32)).new { |hash, name| hash[name] = [] of Int32 }
      syntax.imports.each { |item| bindings[item.name] << item.row unless item.scope }
      syntax.functions.each { |fn| bindings[fn.name] << fn.row unless fn.scope }
      syntax.assignments.each { |item| bindings[item.name] << item.row unless item.scope }
      syntax.calls.each do |call|
        row = call.definition_row || next
        imported = names[call.callee]? || next
        next unless imported < call.row
        head = call.callee.partition('.')[0]
        next if bindings[head].any? { |bound| imported < bound < call.row }
        rows << row
      end
      rows
    end

    private def flask_appbuilder_import_aliases(source : ::String) : Hash(::String, ::String)?
      return unless source.includes?("flask_appbuilder")

      aliases = nil
      source.each_line do |line|
        next unless match = line.match(FAB_FROM_IMPORT_RE)
        match[1].gsub(/[()]/, "").split(",").each do |name|
          name = name.strip
          next if name.empty?
          if parts = name.match(/^([A-Za-z_][A-Za-z0-9_]*)\s+as\s+([A-Za-z_][A-Za-z0-9_]*)$/)
            (aliases ||= Hash(::String, ::String).new)[parts[2]] = parts[1]
          elsif name.matches?(/^[A-Za-z_][A-Za-z0-9_]*$/)
            (aliases ||= Hash(::String, ::String).new)[name] = name
          end
        end
      end
      aliases
    end

    # `Bar, Baz.Qux, metaclass=ABCMeta` -> ["Bar", "Qux"]. Keyword
    # arguments are not base classes, and a dotted or subscripted base
    # (`flask_appbuilder.BaseView`, `Generic[T]`) contributes its final
    # identifier — the name `FAB_BUILTIN_CLASSES` and the class index key on.
    private def parse_python_base_classes(bases : ::String?) : Array(::String)
      return [] of ::String if bases.nil? || bases.empty?

      names = [] of ::String
      split_python_call_args(bases).each do |raw|
        arg = raw.strip
        next if arg.empty?
        next if arg.matches?(/^[A-Za-z_][A-Za-z0-9_]*\s*=/)
        next if arg.starts_with?("*")
        arg = arg.split('[', 2)[0].strip
        segment = arg.split('.').last.strip
        names << segment if segment.matches?(/^[A-Za-z_][A-Za-z0-9_]*$/)
      end
      names
    end

    # `value` continued over the following lines until its brackets close.
    private def collect_python_value(lines : Array(::String), index : Int32, value : ::String) : ::String
      text = strip_python_line_comment(value)
      depth = text.count("({[") - text.count(")}]")
      i = index + 1
      while depth > 0 && i < lines.size
        line = strip_python_line_comment(lines[i])
        text += "\n#{line}"
        depth += line.count("({[") - line.count(")}]")
        i += 1
      end
      text
    end

    # `RouteMethod.REST_MODEL_VIEW_CRUD_SET | {RouteMethod.RELATED, "bulk_delete"}`
    # -> the method names it selects.
    private def fab_route_method_names(expression : ::String) : Array(::String)?
      names = [] of ::String
      expression.scan(/['"]([A-Za-z_]\w*)['"]|\bRouteMethod\.([A-Z_]+)/) do |m|
        if literal = m[1]?
          names << literal
        elsif constant = m[2]?
          if set = FAB_ROUTE_METHOD_SETS[constant]?
            names.concat(set)
          elsif constant.ends_with?("_SET")
            # A set this table does not know: filtering on a guess would
            # drop real routes, so do not filter at all.
            return
          else
            names << constant.downcase
          end
        end
      end
      names.uniq
    end

    # The resolved head of a `class Foo(Bar)` chain: either another
    # declaration in the scanned project or a Flask-AppBuilder built-in.
    private alias FabChainLink = FabClassDecl | ::String

    # Depth-first, left-to-right walk of the base chain. Not a true C3
    # linearisation, but it agrees with one for the shapes FAB views take
    # (single inheritance plus mixins), and the attributes being looked up
    # are set on at most one class in a real chain anyway.
    private def flask_appbuilder_chain(decl : FabClassDecl, fab : FabState) : Array(FabChainLink)
      chain = [] of FabChainLink
      visited = Set(::String).new
      walk_flask_appbuilder_chain(decl, fab, chain, visited, 0)
      chain
    end

    private def walk_flask_appbuilder_chain(decl : FabClassDecl, fab : FabState,
                                            chain : Array(FabChainLink),
                                            visited : Set(::String), depth : Int32) : Nil
      return if depth > 16
      key = "#{decl.path}\t#{decl.name}"
      return unless visited.add?(key)
      chain << decl

      decl.bases.each do |base|
        builtin = fab.aliases[decl.path]?.try(&.[base]?) || base
        if FAB_BUILTIN_CLASSES.has_key?(builtin)
          chain << builtin
          next
        end
        next unless resolved = resolve_flask_appbuilder_base(decl, base, fab)
        walk_flask_appbuilder_chain(resolved, fab, chain, visited, depth + 1)
      end
    end

    # Same file first (a base declared next to its subclass), then the
    # file the import graph points at, then a project-unique name. The
    # last fallback matters because Python re-exports (`from .base import
    # BaseSupersetView` in a package `__init__`) do not always resolve to
    # the file that carries the `class` statement.
    private def resolve_flask_appbuilder_base(decl : FabClassDecl, base : ::String,
                                              fab : FabState) : FabClassDecl?
      if same_file = fab.by_name[base]?.try(&.find { |candidate| candidate.path == decl.path })
        return same_file
      end

      import_map = fab.import_maps[decl.path] ||= find_imported_modules(decl.base_path, decl.path)
      if import_info = import_map[base]?
        source_file = import_info[0]
        unless source_file.empty?
          ensure_flask_appbuilder_file(source_file, decl.base_path, fab)
          if imported = fab.by_name[base]?.try(&.find { |candidate| candidate.path == source_file })
            return imported
          end
        end
      end

      candidates = fab.by_name[base]?
      return if candidates.nil?
      candidates.size == 1 ? candidates[0] : nil
    end

    # A `class Foo(...):` header joined into one logical line, with the
    # index of its last source line.
    #
    # Superset spells a third of its API classes as `class Foo(\n
    # Mixin, Base\n):`, and the caller has to consume those continuation
    # lines — otherwise the closing `):` reads as a dedent that ends the
    # class body before any `@expose` in it. Each line's `#` comment is
    # dropped first: `class CssTemplateModelView(  # pylint: disable=...`
    # otherwise swallows the first base name, which is the one that
    # reaches Flask-AppBuilder.
    private def python_class_header(lines : Array(::String), index : Int32) : Tuple(::String, Int32)
      first = strip_python_line_comment(lines[index].strip)
      delta = python_paren_delta(first)
      return {first, index} if delta <= 0

      pieces = [first]
      i = index + 1
      while i < lines.size
        piece = strip_python_line_comment(lines[i].strip)
        # A base list never contains another construct. Without this the
        # unbalanced `(` of one malformed header swallows the rest of the
        # file, taking every later class's routes with it.
        break if piece.starts_with?("class ") || piece.starts_with?("def ") ||
                 piece.starts_with?("async def ") || piece.starts_with?('@')
        pieces << piece
        delta += python_paren_delta(piece)
        break if delta <= 0
        i += 1
      end
      {pieces.join(' '), Math.min(i, lines.size - 1)}
    end

    private def strip_python_line_comment(line : ::String) : ::String
      comment_index = line.index('#')
      comment_index ? line[0, comment_index].rstrip : line
    end

    # Phase two: resolve each `@expose`-carrying class against the chain
    # collected in phase one and emit its endpoints at the composed URL.
    private def emit_flask_appbuilder_endpoints(fab : FabState) : Nil
      # Several route classes usually share one module; splitting its
      # content once per class re-allocates every line of it.
      lines_by_path = Hash(::String, Array(::String)).new
      # A registered class whose module never names Flask-AppBuilder (it
      # subclasses a project base) is collected through the registering
      # file's imports, like an intermediate base.
      fab.registrations.each do |name, path, base_path|
        next if fab.by_name.has_key?(name)
        import_map = fab.import_maps[path] ||= find_imported_modules(base_path, path)
        if source_file = import_map[name]?.try(&.[0])
          ensure_flask_appbuilder_file(source_file, base_path, fab) unless source_file.empty?
        end
      end
      chains = fab.decls.to_h { |decl| {decl, flask_appbuilder_chain(decl, fab)} }
      # A registration is evidence only when it names a class seen here: a
      # loop variable (`add_api(api)`) or a Flask-Admin `add_view(ModelView(...))`
      # says nothing. With none, every class counts as served.
      registered = fab.registered.select { |name| fab.by_name.has_key?(name) }.to_set
      # A class another one subclasses is a base: its `@expose` routes are
      # served under each subclass, not under a URL built from its own
      # name, unless it is registered itself.
      bases = Set(FabClassDecl).new
      chains.each do |decl, chain|
        chain.each { |link| bases << link if link.is_a?(FabClassDecl) && link != decl }
      end

      fab.decls.each do |decl|
        next if bases.includes?(decl) && !registered.empty? && !registered.includes?(decl.name)

        chain = chains[decl]? || flask_appbuilder_chain(decl, fab)
        kind = nil
        route_base = nil
        resource_name = nil
        version = nil
        include_methods = nil
        exclude_methods = nil
        model_rest = false
        # `{declaring class, expose}`, nearest class first; a subclass's
        # method overrides the base's of the same name.
        exposes = [] of Tuple(FabClassDecl, FabExpose)
        chain.each do |link|
          case link
          in ::String
            builtin = FAB_BUILTIN_CLASSES[link]
            kind ||= builtin[0]
            route_base = route_base.nil? ? builtin[1] : route_base
            resource_name ||= builtin[2]
            version ||= builtin[3]
            model_rest ||= link == "ModelRestApi"
          in FabClassDecl
            route_base = route_base.nil? ? link.route_base : route_base
            resource_name ||= link.resource_name
            version ||= link.version
            include_methods ||= link.include_methods
            exclude_methods ||= link.exclude_methods
            link.exposes.each do |expose|
              # Stacked `@expose` on one method are all served; a nearer
              # class's method of the same name overrides this one.
              next if expose.handler && exposes.any? { |owner, seen| owner != link && seen.handler == expose.handler }
              exposes << {link, expose}
            end
          end
        end

        # A chain that never reaches a Flask-AppBuilder class is not a FAB
        # view: `@expose` alone says nothing about where the class mounts,
        # and guessing gives exactly the bare-suffix URL this pass exists
        # to stop reporting.
        next if kind.nil?

        base = if explicit = route_base
                 explicit
               elsif kind == FAB_API_KIND
                 "/api/#{version || "v1"}/#{(resource_name || decl.name).downcase}"
               else
                 "/#{decl.name.downcase}"
               end

        # Only a class the app hands to `add_api` serves them (any class
        # when the scan sees no registration at all).
        if model_rest && (registered.empty? || registered.includes?(decl.name))
          FAB_MODEL_REST_ROUTES.each do |handler, method, suffix|
            next unless fab_route_served?(handler, include_methods, exclude_methods)
            next if exposes.any? { |_, expose| expose.handler == handler }
            normalized_path, path_params = Noir::URLPath.rewrite_params(Helper.normalized_join(base, suffix), Noir::URLPath::ANGLE_CONVERTER_FIRST, unique: true)
            endpoint = Endpoint.new(normalized_path, method, path_params,
              Details.new(PathInfo.new(decl.path, decl.line_index + 1)))
            # These three built-in handlers carry @rison in ModelRestApi.
            endpoint.push_param(Param.new("q", "", "query")) if handler.in?("get_list", "get", "info")
            # Flask-AppBuilder stacks `@protect()` on each of these: a
            # permission check that admits anonymous callers only when the
            # Public role holds the permission.
            description = "flask-appbuilder ModelRestApi protect (a setting can make it public)"
            permission = PythonAuthAccess.fab_permission(FAB_MODEL_REST_PERMISSIONS[handler]? || handler, decl.name)
            requires = Access.clauses(PythonAuthAccess.fab(permission, description), description)
            endpoint.add_tag(Tag.new("auth", "Protected by #{description}", "flask_auth", requires: requires))
            result << endpoint
          end
        end

        exposes.each do |owner, expose|
          next unless fab_route_served?(expose.handler, include_methods, exclude_methods)
          lines = lines_by_path[owner.path] ||= fetch_file_content(owner.path).split("\n")
          # `route_base` becomes the blueprint's `url_prefix`, so Flask joins
          # it as `url_prefix.rstrip("/") + rule`: `@expose("/")` on
          # `route_base = "/api/v1/chart"` is `/api/v1/chart/`, WITH the
          # trailing slash (Superset's own OpenAPI spells it that way).
          normalized_path, path_params = Noir::URLPath.rewrite_params(Helper.normalized_join(base, expose.route_path), Noir::URLPath::ANGLE_CONVERTER_FIRST, unique: true)
          def_line = find_def_line(lines, expose.line_index)
          codeblock = def_line.try { |index| parse_code_block(lines[index..]) }
          expose.methods.each do |method|
            params = path_params.dup
            if codeblock
              scoped = scoped_handler_lines(codeblock.lines, method)
              syntax = Noir::PythonSourceIndex.parse(scoped.join('\n'))
              fields = fab_request_params(syntax, owner.path, method, owner)
              params.concat(get_filtered_params(method, fields))
              delegated = model_rest && fab_delegates_rison?(syntax, chain, owner)
            end

            endpoint = Endpoint.new(normalized_path, method, params,
              Details.new(PathInfo.new(owner.path, expose.line_index + 1)))
            endpoint.push_param(Param.new("q", "", "query")) if expose.rison || delegated
            if def_line
              endpoint.handler = handler_at(lines, def_line, owner.path)
              if codeblock
                push_callees_from(endpoint, codeblock, def_line, owner.path,
                  definition_base_path: python_base_path_for(owner.path),
                  source: fetch_file_content(owner.path))
              end
            end
            result << endpoint
          end
        end
      end
    end

    # An override can delegate to the decorated ModelRestApi implementation.
    # Each intervening mixin must also delegate to the same method.
    private def fab_delegates_rison?(syntax, chain, owner) : Bool
      handler = syntax.functions.first? || return false
      return false unless handler.name.in?("get_list", "get", "info")
      return false unless syntax.calls.any? { |call| call.scope == handler.row && call.receiver == "super()" && call.name == handler.name }
      start = chain.index(owner) || return false
      chain.each_with_index do |link, index|
        next if index <= start
        if link.is_a?(FabClassDecl)
          source = python_syntax(fetch_file_lines(link.path))
          methods = source.methods_by_scope[link.line_index]?
          override = methods.try(&.find { |decl| decl.name == handler.name }) || next
          return false unless source.calls.any? { |call| call.scope == override.row && call.receiver == "super()" && call.name == handler.name }
        elsif link == "ModelRestApi"
          return true
        end
      end
      false
    end

    # A local import in a different handler may bind the same name to a
    # different parser. Resolve only imports visible at this call site.
    private def fab_mapping_function(syntax, path, call)
      source = python_syntax(fetch_file_lines(path))
      scope = syntax.non_comprehension_scope(call.scope)
      local = syntax.imports.reverse_each.find { |item| item.scope == scope && item.name == call.name && item.row <= call.row }
      imported = local || source.imports.reverse_each.find { |item| item.scope.nil? && item.name == call.name }
      if imported
        mod, _, name = imported.target.rpartition('.')
        return if mod.empty?
        statement = "from #{mod} import #{name}"
        symbols = Noir::ImportGraph::Python.find_imported_symbols(python_package_root(path), path, statement)
        path, name = symbols[name]? || return
        source = python_syntax(fetch_file_lines(path))
      else
        name = call.name
      end
      helper = source.functions.find { |decl| decl.scope.nil? && decl.name == name } || return
      {path, helper}
    end

    # FAB handlers commonly delegate to a method on the view, or pass a
    # mapping through a module-level wrapper to a parser. Follow at most
    # two calls, binding only arguments known to hold request mappings.
    private def fab_request_params(syntax : Noir::PythonSourceIndex, path : ::String, method : ::String,
                                   owner : FabClassDecl?, bindings = nil, depth : Int32 = 0) : Array(Param)
      forwarded = Noir::PythonRequestFields::Forwarded.new if depth < 2
      fields = Noir::PythonRequestFields.extract(syntax, "request", REQUEST_ATTRIBUTES,
        bindings: bindings, forwarded: forwarded, header_properties: HEADER_PROPERTIES).map { |key, type| Param.new(key, "", type) }
      return fields unless forwarded && (function = syntax.functions.first?)
      syntax.calls.each_with_index do |call, index|
        scope = syntax.non_comprehension_scope(call.scope)
        next unless scope == function.row
        # Comprehensions run in the handler, but their targets can hide a
        # parser or `self`. A lambda still belongs to a different callable.
        if call.scope != scope
          callee_name = call.receiver.empty? ? call.name : call.receiver.partition('.').first
          expression_scope = call.scope
          shadowed = false
          while expression_scope && expression_scope != scope
            declaration = syntax.scope_declaration(expression_scope) || break
            shadowed ||= declaration.params.any?(&.name.==(callee_name))
            expression_scope = declaration.scope
          end
          next if shadowed
        end
        if owner && call.receiver == "self" && function.params.first?.try(&.name) == "self"
          methods = python_syntax(fetch_file_lines(path)).methods_by_scope[owner.line_index]?
          helper = methods.try(&.find { |decl| decl.name == call.name }) || next
          next if helper.name == function.name
          file = path
          inputs = nil
        elsif args = forwarded[index]?
          next if function.params.any? { |param| param.name == call.name }
          next if syntax.assignments.any? { |item| item.scope == scope && item.name == call.name }
          next if syntax.functions.any? { |decl| decl.scope == scope && decl.name == call.name }
          file, helper = fab_mapping_function(syntax, path, call) || next
          inputs = {} of ::String => ::String
          args.each do |position, kind|
            arg = call.args[position]
            next if !arg.keyword && call.args.any?(&.kind.==("list_splat"))
            name = arg.keyword || helper.params[position]?.try(&.name) || next
            next unless helper.params.any? { |param| param.name == name && !name.starts_with?('*') }
            inputs[name] = kind
          end
          next if inputs.empty?
        else
          next
        end
        lines = fetch_file_lines(file)[helper.row..helper.end_row]
        scoped = Noir::PythonMethodGuard.lines_for(lines, method)
        target = Noir::PythonSourceIndex.parse(scoped.join('\n'))
        fields.concat(fab_request_params(target, file, method, nil, inputs, depth + 1))
      end
      fields
    end

    # FAB registers a method only if `include_route_methods` (when set)
    # names it and `exclude_route_methods` does not.
    private def fab_route_served?(handler : ::String?, only : Array(::String)?, excluded : Array(::String)?) : Bool
      return true unless handler
      return false if only && !only.includes?(handler)
      !(excluded && excluded.includes?(handler))
    end

    private def parse_flask_appbuilder_expose_call(line : ::String) : Tuple(::String, Array(::String))?
      match = line.match(/@expose\s*\((.*)\)\s*$/m)
      return unless match

      args = split_python_call_args(match[1])
      route_path = ""
      args.each do |arg|
        stripped = arg.strip
        next if stripped.empty?
        break if stripped.matches?(/^[A-Za-z_][A-Za-z0-9_]*\s*=/)
        if string_match = stripped.match(/^[rf]?['"]([^'"]*)['"]/)
          route_path = string_match[1]
          break
        end
      end

      args.each do |arg|
        if url_match = arg.match(/^\s*(?:url|rule)\s*=\s*[rf]?['"]([^'"]*)['"]/)
          route_path = url_match[1]
          break
        end
      end

      route_path = "/" if route_path.empty?
      methods = [] of ::String
      args.each do |arg|
        next unless arg.matches?(/^\s*methods\s*=/)
        arg.scan(/['"]([A-Za-z]+)['"]/) do |method_match|
          method = method_match[1].upcase
          methods << method if HTTP_METHODS.any? { |known| known.upcase == method }
        end
      end
      methods << "GET" if methods.empty?

      {route_path, methods.uniq}
    end

    private def join_flask_paths(prefix : ::String, path : ::String) : ::String
      path == "/" ? Helper.normalize_path(prefix) : Helper.normalized_join(prefix, path)
    end

    private def extract_add_url_rule_function_name(args_str : ::String) : ::String
      if view_func_match = args_str.match(VIEW_FUNC_KWARG_RE)
        return view_func_match[1]
      end

      positional_parts = split_python_call_args(args_str)
      view_arg = if positional_parts.size >= 3
                   positional_parts[2]
                 elsif positional_parts.size == 2
                   positional_parts[1]
                 else
                   ""
                 end
      view_arg.matches?(DOTTED_REFERENCE_RE) ? view_arg : ""
    end

    # A multi-verb route often uses the same source for successive verbs.
    # Retain just that handler instead of evicting modules from the shared cache.
    @last_handler : Tuple(::String, Noir::PythonSourceIndex)?

    private def handler_syntax(source : ::String) : Noir::PythonSourceIndex
      if (last = @last_handler) && last[0] == source
        return last[1]
      end
      syntax = Noir::PythonSourceIndex.new(source)
      @last_handler = {source, syntax}
      syntax
    end

    # Use the same syntax for direct reads, helper calls, forms and
    # reqparse. The JSON helper list contains only calls reached with
    # a live request-body binding and a literal key collection.
    private def extract_request_params(lines : Array(::String), method : ::String, path : ::String?) : Array(Param)
      syntax = handler_syntax(lines.join('\n'))
      return request_fields(syntax) unless path
      helpers = [] of Noir::PythonSourceIndex::Call if syntax.calls.any? { |call| call.args[1]?.try(&.strings) }
      params = [] of Param
      helper_request_params(syntax, path, method, 0, Set(HelperVisit).new, params, json_helpers: helpers)
      helpers.try &.each do |call|
        next unless reads_listed_keys?(path, call.callee)
        call.args[1].strings.try &.each { |key| params << Param.new(key, "", "json") }
      end
      return params if syntax.calls.empty?
      reqparse_params(syntax, path, method, params)
      form_request_params(syntax, path, params)
      params
    end

    private def form_request_params(syntax : Noir::PythonSourceIndex, path : ::String, params : Array(Param)) : Nil
      forms = Set(::String).new
      syntax.calls.each do |call|
        first = call.args.first?.try(&.value)
        if call.argument(0, "formdata").try(&.value) == "request.form"
          forms << call.callee
        elsif !call.keyword("formdata") && !first.try(&.starts_with?("request.")) && call.name[0]?.try(&.uppercase?) && flask_form?(path, call.callee)
          forms << call.callee
        end
      end
      forms.each do |form|
        form_lines, class_index, form_path = class_definition(path, form) || next
        # The fields of the form and of the project forms it inherits.
        class_view_chain(form_path, form_lines, class_index).each do |link|
          python_syntax(link.lines).calls.each do |call|
            next unless call.scope == link.def_index && call.name.ends_with?("Field")
            call.binding.try { |field| params << Param.new(field, "", "form") }
          end
        end
      end
    end

    # A constructor name alone says nothing about its mapping semantics.
    # Check the module binding, then the actual class in the project.
    private def mapping_constructors(syntax : Noir::PythonSourceIndex, path : ::String, returned : ::String? = nil) : Set(::String)?
      constructions = syntax.constructions
      return unless constructions || returned
      allowed = Set(::String).new
      allowed << returned if returned && mapping_constructor?(path, returned)
      constructions.try &.each_value do |construction|
        name = construction.constructor || next
        allowed << name if !allowed.includes?(name) && mapping_constructor?(path, name)
      end
      allowed
    end

    private def mapping_constructor?(path, name) : Bool
      source = python_syntax(fetch_file_lines(path))
      binding = source.visible_binding(name, nil, Int32::MAX)
      if name == "dict"
        return binding.nil?
      end
      if binding.is_a?(Noir::PythonSourceIndex::Import)
        file, target = imported_declaration(path, name) || return false
        source = python_syntax(fetch_file_lines(file))
        binding = source.visible_binding(target, nil, Int32::MAX)
      end
      return false unless binding.is_a?(Noir::PythonSourceIndex::Declaration)
      row = binding.row
      return false unless source.class_rows.has_key?(row) && binding.bases == ["dict"]
      return false if source.visible_binding("dict", nil, row) || source.decorators.has_key?(row)
      return false if source.local_names(row).try { |names| names.includes?("__init__") || names.includes?("__new__") }
      true
    end

    # Only cache direct, argument-free calls to a unique project function.
    # Calls with arguments still participate in normal helper traversal.
    @mapping_returns = Hash(::String, Noir::PythonRequestFields::Inputs).new

    private def mapping_returns(syntax, path, sites)
      return unless sites
      sites.each do |i|
        call = syntax.calls[i]
        next unless call.binding && call.args.empty?
        cache = @mapping_returns[path] ||= Noir::PythonRequestFields::Inputs.new
        cache[call.callee] = returned_mapping(path, call.callee) unless cache.has_key?(call.callee)
      end
      @mapping_returns[path]?
    end

    private def returned_mapping(path, name)
      file, index, binding = key_declaration(path, name) || return
      return unless binding.is_a?(Noir::PythonSourceIndex::Declaration)
      row = binding.row
      return if index.decorators.has_key?(row) || binding.body.includes?("yield")
      return unless index.function_rows.has_key?(row) && fetch_file_lines(file)[row].starts_with?("def ")
      return unless binding.params.all? { |param| !param.default.empty? || param.name.starts_with?('*') }
      return if binding.params.any?(&.name.==("request"))
      call = index.returned_call(row)
      return if call && (!call.receiver.empty? || call.args.size != 1)
      return unless call || index.returned_values.has_key?(row)
      constructors = mapping_constructors(index, file, call.try(&.name)) || Set(::String).new
      Noir::PythonRequestFields.returned_mapping(index, row, "request", REQUEST_ATTRIBUTES, constructors)
    end

    private alias KeyHelper = Noir::PythonRequestKeys::Helper
    @key_helpers = Hash(Tuple(::String, ::String), KeyHelper?).new
    @key_constants = Hash(Tuple(::String, ::String?), Hash(::String, ::String)).new

    # Resolve a single project import. A name rebound by the importing
    # module no longer identifies the function or constant it imported.
    private def key_declaration(path, name)
      owner = python_syntax(fetch_file_lines(path))
      return if name.includes?('.') && owner.module_binds?(name)
      binding = owner.unique_module_binding(name.partition('.')[0]) || return
      if binding.is_a?(Noir::PythonSourceIndex::Import)
        file, target = imported_declaration(path, name) || return
        index = python_syntax(fetch_file_lines(file))
        {file, index, index.unique_module_binding(target)}
      elsif !name.includes?('.')
        {path, owner, binding}
      end
    end

    # Resolve only referenced imports. The same source may be reached
    # with different module names, or scanned as an entry point.
    private def key_exports(path, module_name = nil)
      @key_constants[{path, module_name}] ||= python_syntax(fetch_file_lines(path)).request_key_strings(module_name)
    end

    private def key_constants(path) : Noir::PythonRequestKeys::Lookup
      Noir::PythonRequestKeys::Lookup.new { |name| key_constant(path, name) }
    end

    private def key_constant(path, name) : ::String?
      if value = key_exports(path)[name]?
        return value
      end
      root, _, tail = name.partition('.')
      binding = python_syntax(fetch_file_lines(path)).unique_module_binding(root)
      return unless binding.is_a?(Noir::PythonSourceIndex::Import)
      file, target = imported_declaration(path, name) || return
      mod = tail.empty? ? binding.target.rpartition('.')[0] : binding.target
      # A relative import does not establish an absolute __name__.
      module_name = mod unless mod.empty? || mod.starts_with?('.')
      key_exports(file, module_name)[target]?
    end

    private def key_helper(path, name) : KeyHelper?
      key = {path, name}
      return @key_helpers[key] if @key_helpers.has_key?(key)
      value = find_key_helper(path, name)
      Noir::ExtractionResultCache.store_capped(@key_helpers, key, value, 256)
    end

    private def find_key_helper(path, name) : KeyHelper?
      file, index, binding = key_declaration(path, name) || return
      return unless binding.is_a?(Noir::PythonSourceIndex::Declaration)
      row = binding.row
      return unless index.function_rows.has_key?(row)
      replacement = index.decorators.has_key?(row)
      if replacement
        decorators = index.bare_decorators[row]? || return
        return unless decorators.size == 1 && index.decorators[row].size == 1
        wrapper = index.unique_module_binding(decorators.first)
        return unless wrapper.is_a?(Noir::PythonSourceIndex::Declaration) && wrapper.row < row
        return unless index.function_rows.has_key?(wrapper.row)
        return if index.decorators.has_key?(wrapper.row)
        binding = wrapper
        row = wrapper.row
      end
      return if binding.end_row - row > 32
      source = fetch_file_lines(file)[row..binding.end_row].join('\n')
      Noir::PythonRequestKeys.helper(source, key_constants(file), replacement: replacement)
    end

    private alias HelperVisit = Tuple(::String, Int32, Int32, Noir::PythonRequestFields::Inputs)
    @helper_syntax = Hash(Tuple(::String, Int32, ::String), Noir::PythonSourceIndex).new

    private alias HelperFields = Tuple(Array(Tuple(::String, ::String)), Noir::PythonRequestFields::HelperCalls?)
    @unbound_fields = Hash(Tuple(::String, Noir::PythonSourceIndex, Int32?, Int32), HelperFields).new

    # A handler may call another view which builds a response via a
    # shared helper, which in turn reads the individual request fields.
    MAX_HELPER_DEPTH = 3
    # Limit fan-out in the additional frame without cutting off direct
    # or second-level calls in a wide handler.
    MAX_DEEP_VISITS = 1024

    @module_constructors = Hash(::String, Set(::String)?).new

    private def helper_target(path, call, source = nil)
      if call.receiver.empty?
        return if call.name.starts_with?("__") || Noir::PythonCalleeExtractor::BUILTINS.includes?(call.name)
      else
        # Only follow a single, explicitly imported module receiver.
        return if call.receiver.includes?('.')
        # Ordinary mapping methods should not trigger import resolution
        # for the entire file. Only the module index can rule out imports.
        if source && !@import_symbols_cache.has_key?(path)
          return unless source.unique_module_binding(call.receiver).is_a?(Noir::PythonSourceIndex::Import)
        end
        return unless imported_symbols(path)[call.receiver]?.try(&.[1].empty?)
      end
      function_definition(path, call.callee)
    end

    # Cache just one frame of a shared helper with no caller-specific
    # inputs. The syntax already reflects method guards. Nested calls
    # still use the current verb, depth and visited set.
    private def helper_fields(syntax, path, depth, bindings, json_helpers, module_row) : HelperFields
      if bindings && bindings.empty? && !json_helpers
        key = {path, syntax, module_row, depth}
        if cached = @unbound_fields[key]?
          return cached
        end
      end
      sites = nil.as(Set(Int32)?)
      root = module_row || syntax.functions.first?.try(&.row)
      events = module_row.try { |row| syntax.function_events(row) } || syntax.event_slice
      builtin_type = true
      events.each do |event|
        next unless event.kind.call?
        call = syntax.calls[event.index]
        builtin_type = !python_syntax(fetch_file_lines(path)).module_binds?("type") if call.callee == "type"
        next unless depth < MAX_HELPER_DEPTH && call.scope == root && helper_target(path, call)
        (sites ||= Set(Int32).new) << event.index
      end
      calls = Noir::PythonRequestFields::HelperCalls.new if sites
      if calls || (syntax.key_reads && events.any?(&.kind.key_read?))
        constants = key_constants(path)
        functions = ->(name : ::String) { key_helper(path, name) } unless syntax.calls.empty?
      end
      # Constructor visibility is shared by all slices of this module.
      constructors = if module_row
                       @module_constructors.fetch(path) { @module_constructors[path] = mapping_constructors(syntax, path) }
                     else
                       mapping_constructors(syntax, path)
                     end
      fields = Noir::PythonRequestFields.extract(syntax, "request", REQUEST_ATTRIBUTES,
        events: events, root_scope: root, bindings: bindings, helper_calls: calls, helper_sites: sites, constants: constants, key_functions: functions,
        header_properties: HEADER_PROPERTIES, mapping_returns: mapping_returns(syntax, path, sites),
        json_helpers: json_helpers, builtin_type: builtin_type, constructors: constructors)
      result = {fields, calls}
      Noir::ExtractionResultCache.store_capped(@unbound_fields, key, result, 128) if key
      result
    end

    private def helper_request_params(syntax : Noir::PythonSourceIndex, path : ::String, method : ::String, depth : Int32,
                                      seen : Set(HelperVisit), params : Array(Param), bindings : Noir::PythonRequestFields::Inputs? = nil,
                                      json_helpers : Array(Noir::PythonSourceIndex::Call)? = nil, module_row : Int32? = nil) : Nil
      fields, calls = helper_fields(syntax, path, depth, bindings, json_helpers, module_row)
      fields.each do |name, type|
        params << Param.new(name, "", type)
      end
      follow_helpers(syntax, path, method, depth, seen, params, calls) if calls
    end

    private def follow_helpers(syntax, path, method, depth, seen, params, calls) : Nil
      calls.each do |index, values|
        break if depth == MAX_HELPER_DEPTH - 1 && seen.size >= MAX_DEEP_VISITS
        call = syntax.calls[index]
        name = call.callee
        lines, row, file = function_definition(path, name) || next
        source = python_syntax(lines)
        function = source.function_rows[row]? || next
        # A partial can bind leading arguments outside this call site.
        expected_name = imported_declaration(path, name).try(&.[1]) || name
        inputs = if function.name == expected_name
                   Noir::PythonRequestFields.helper_inputs(function.params, call, values)
                 else
                   Noir::PythonRequestFields::Inputs.new
                 end
        next unless seen.add?({file, row, depth, inputs})
        # Unguarded helpers share the module's event storage. A guard
        # needs a separate, verb-specific index after specialization.
        if function.body.includes?("request.method")
          key = {file, row, method}
          unless helper = @helper_syntax[key]?
            scoped = Noir::PythonMethodGuard.lines_for(lines[row..function.end_row], method)
            helper = Noir::PythonSourceIndex.parse(scoped.join('\n'))
            Noir::ExtractionResultCache.store_capped(@helper_syntax, key, helper, 256)
          end
          helper_request_params(helper, file, method, depth + 1, seen, params, inputs)
        else
          helper_request_params(source, file, method, depth + 1, seen, params, inputs, module_row: row)
        end
      end
    end

    # `{lines, def index}` of function `name` as `path` refers to it: a
    # module-level `def` in `path`, or the definition it imports.
    @function_definitions = Hash(Tuple(::String, ::String), Tuple(Array(::String), Int32, ::String)?).new

    # A module-level `name = partial(func, ...)` binds `name` to `func`.
    # Every endpoint asks about each name it calls, so answers are kept.
    private def function_definition(path : ::String, name : ::String) : Tuple(Array(::String), Int32, ::String)?
      key = {path, name}
      return @function_definitions[key] if @function_definitions.has_key?(key)
      @function_definitions[key] = scan_function_definition(path, name)
    end

    private def scan_function_definition(path : ::String, name : ::String, alias_hop : Bool = true) : Tuple(Array(::String), Int32, ::String)?
      # Use the unique module binding. A same-named method can
      # appear earlier in the file, and later writes can replace a def.
      file, source, binding = key_declaration(path, name) || return
      if binding.is_a?(Noir::PythonSourceIndex::Declaration)
        row = binding.row
        return unless source.function_rows.has_key?(row) && source.function_events(row)
        return if source.decorators.has_key?(row) && key_helper(path, name)
        return {fetch_file_lines(file), row, file}
      end
      return unless alias_hop && binding.is_a?(Noir::PythonSourceIndex::Assignment)
      if m = binding.value.match(/\A(?:functools\.|funcy\.)?partial\(\s*([A-Za-z_]\w*)\s*[,)]/)
        return scan_function_definition(file, m[1], false)
      end
      nil
    end

    private def class_definition(path : ::String, name : ::String) : Tuple(Array(::String), Int32, ::String)?
      target = imported_declaration(path, name) || (name.includes?('.') ? return : {path, name})
      return if target[1].empty?
      lines = fetch_file_lines(target[0])
      idx = find_python_class_def(lines, target[1])
      {lines, idx, target[0]} if idx >= 0
    end

    @flask_forms = Hash(Tuple(::String, ::String), Bool).new

    # Whether class `name`, as `path` refers to it, is a Flask-WTF form:
    # `FlaskForm` is among its bases, directly or through project ones.
    private def flask_form?(path : ::String, name : ::String) : Bool
      @flask_forms.fetch({path, name}) do
        @flask_forms[{path, name}] = !!class_definition(path, name).try do |(lines, idx, file)|
          class_view_chain(file, lines, idx).any? do |link|
            python_class_header(link.lines, link.def_index)[0].matches?(/[(,\s.]FlaskForm\s*[,)\[]/)
          end
        end
      end
    end

    # Whether `name` reads, from its first argument, each key its second
    # argument lists: funcy's `project(mapping, keys)` by its documented
    # contract, a project helper by a `for k in keys` loop that subscripts,
    # `.get`s or `in`-tests the first argument with `k`.
    private def reads_listed_keys?(path : ::String, name : ::String) : Bool
      source = fetch_file_content(path)
      return true if name == "project" && source.matches?(/^\s*from\s+funcy\s+import\s+[^\n]*\bproject\b/m)
      return true if name == "funcy.project" && source.matches?(/^\s*import\s+funcy\b/m)
      return false if name.includes?('.')
      lines, idx, _ = function_definition(path, name) || return false
      args = lines[idx].match(/\(\s*([A-Za-z_]\w*)\s*,\s*([A-Za-z_]\w*)/) || return false
      mapping, keys = args[1], args[2]
      helper_body = extract_function_body(lines, idx)
      helper_body.scan(/\bfor\s+([A-Za-z_]\w*)\s+in\s+#{keys}\b/).any? do |loop|
        key = loop[1]
        helper_body.matches?(/\b#{key}\s+(?:not\s+)?in\s+#{mapping}\b|\b#{mapping}\s*\[\s*#{key}\s*\]|\b#{mapping}\.get\(\s*#{key}\b/)
      end
    end

    # Extracts parameters from the decorator
    def extract_params_from_decorator(path : ::String, lines : Array(::String), line_index : Int32, direction : Symbol = :down) : Tuple(Array(Param), Int32)
      params = [] of Param
      codeline_index = (direction == :down) ? line_index + 1 : line_index - 1
      # Carry the decorator line's paren delta forward when walking
      # downward so multi-line decorator headers
      # (`@app.route(\n  "/x",\n  methods=[...],\n)`) don't cause
      # the loop to bail on the first continuation line — without
      # this, `@app.route(` ate everything up to the matching `)`
      # was treated as "not a decorator and not a def", skipping
      # the whole route. `find_def_line` got the same fix earlier.
      # Counted with the comment- and docstring-aware call delta, so a
      # `(` in a trailing `# comment` does not hold the decorator open.
      paren_depth = 0
      triple : Char? = nil
      if direction == :down && (deco_line = lines[line_index]?)
        paren_depth, triple = python_call_line_delta(deco_line, nil)
      end

      # Iterate through the lines until the decorator ends
      while (direction == :down && codeline_index < lines.size) || (direction == :up && codeline_index >= 0)
        current_line = lines[codeline_index]
        # Skip empty/blank lines
        if current_line.strip.empty?
          codeline_index += (direction == :down ? 1 : -1)
          next
        end
        # Still inside the decorator's continuation parens — accept
        # the line as decorator content and keep walking without
        # checking the `\s*@` prefix.
        if direction == :down && paren_depth > 0
          line_delta, triple = python_call_line_delta(current_line, triple)
          paren_depth += line_delta
          codeline_index += 1
          next
        end
        decorator_match = current_line.match /\s*@/
        break if decorator_match.nil?
        if direction == :down
          line_delta, triple = python_call_line_delta(current_line, triple)
          paren_depth += line_delta
        end

        # Extract parameters from the expect decorator
        # https://flask-restx.readthedocs.io/en/latest/swagger.html#the-api-expect-decorator
        expect_match = lines[codeline_index].match /\s*@.+\.expect\(\s*(#{DOT_NATION})/
        unless expect_match.nil?
          parser = get_parser(path)
          if parser.@global_variables.has_key?(expect_match[1])
            gv = parser.@global_variables[expect_match[1]]
            if gv.type == "Namespace.model"
              model = gv.value.split("model(", 2)[1]
              parameter_dict_literal = model.split("{", 1)[-1]

              field_pos_list = [] of Tuple(Int32, Int32)
              parameter_dict_literal.scan(/['"]([^'"]*)['"]:\s*fields\./) do |match|
                match_begin = match.begin(0)
                match_end = match.end(0)
                field_pos_list << Tuple.new(match_begin, match_end)
              end

              field_pos_list.each_with_index do |field_pos, index|
                field_begin_pos = field_pos[0]
                # End the slice exactly before the next field begins. The old
                # `-1 + next_start + field_pos[1]` over-extended well past the
                # next field, leaking its default value into this one.
                field_end_pos = (index == field_pos_list.size - 1) ? -1 : field_pos_list[index + 1][0] - 1

                field_literal = parameter_dict_literal[field_begin_pos..field_end_pos]
                field_key_literal, field_value_literal = field_literal.split(":", 2)
                field_key = field_key_literal.strip[1..-2]
                default_value = ""
                default_assign_match = /default=(.+)/.match(field_value_literal)
                if default_assign_match
                  rindex = default_assign_match[1].rindex(",")
                  rindex = default_assign_match[1].rindex(")") if rindex.nil?
                  unless rindex.nil?
                    default_value = default_assign_match[1][..rindex - 1].strip
                    if default_value[0] == "'" || default_value[0] == '"'
                      default_value = default_value[1..-2]
                    end
                  end
                end

                params << Param.new(field_key, default_value, "query")
              end
            end
          end
        end

        codeline_index += (direction == :down ? 1 : -1)
      end

      return params, [lines.size - 1, codeline_index].min
    end

    private def extract_namespace_prefix(parser : PythonParser, key : ::String, prefix : ::String) : ::String
      variable = parser.@global_variables[key]? || return prefix
      return prefix unless variable.type == "Namespace"
      call = Noir::PythonSourceIndex.parse(variable.value).calls.find(&.name.==("Namespace")) || return prefix
      namespace = call.args.find(&.keyword.==("path")).try(&.literal) || call.argument(0, "name").try(&.literal) || return prefix
      File.join(prefix, namespace)
    end
  end
end
