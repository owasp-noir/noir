require "../../engines/python_engine"
require "../../../miniparsers/python_route_extractor_ts"
require "./python_helper"
require "../../../utils/top_level_split"

module Analyzer::Python
  class CherryPy < PythonEngine
    analyzer_for "python_cherrypy"

    # Reference: https://docs.cherrypy.dev/en/latest/basics.html
    #            https://docs.cherrypy.dev/en/latest/tutorials.html
    #
    # CherryPy's DEFAULT dispatcher is object-traversal, not explicit route
    # registration: URL path segments walk a tree of nested Python objects,
    # and any `@cherrypy.expose`d method becomes a URL segment named after
    # itself (with `index` serving the object's own path and `default`
    # acting as a catch-all for otherwise-unmatched trailing segments).
    #
    #   class Users:
    #       @cherrypy.expose
    #       def index(self):       # -> GET /users/
    #           ...
    #       @cherrypy.expose
    #       def profile(self, id): # -> GET /users/profile/<id>
    #           ...
    #
    #   class Root:
    #       users = Users()
    #       @cherrypy.expose
    #       def index(self):       # -> GET /
    #           ...
    #
    #   cherrypy.quickstart(Root())
    #
    # There is no route string anywhere in this source — the URL is
    # *inferred* by walking the object graph starting from whatever is
    # passed to `cherrypy.quickstart()` / `cherrypy.tree.mount()` /
    # `cherrypy.Application()`. This analyzer reconstructs that walk
    # statically:
    #
    #   1. Find every `cherrypy.quickstart(root_expr, prefix)` /
    #      `cherrypy.tree.mount(root_expr, prefix)` /
    #      `cherrypy.Application(root_expr, prefix)` call and resolve
    #      `root_expr` to the class that defines the root object (bare
    #      `Root()`, a pre-assigned variable, or a cross-file/cross-module
    #      reference — the same `import_map` cross-file resolution the
    #      Falcon analyzer uses for resource classes).
    #   2. Walk that class's `@cherrypy.expose`d methods, mapping each
    #      method name to a URL segment (see path-mapping rules below),
    #      and each simple `attr = SomeClass()` class-body assignment to
    #      a nested branch of the tree, recursing into `SomeClass`.
    #
    # CherryPy also supports an explicit REST-ish alternative,
    # `MethodDispatcher`, configured per mount point via
    # `{'request.dispatch': cherrypy.dispatch.MethodDispatcher()}`. Under
    # that dispatcher a whole class is exposed (`@cherrypy.expose` on the
    # class itself, or a bare `exposed = True` class attribute) and its
    # UPPERCASE HTTP-verb-named methods (`GET`, `POST`, `PUT`, `DELETE`, …)
    # answer that verb directly at the class's own URL — no extra path
    # segment for the method name. Rather than trace which mount points
    # are actually configured with `MethodDispatcher` (real config wiring
    # is often in a separate file/dict noir can't reliably bind back to a
    # mount call), this analyzer applies the MethodDispatcher shape
    # per-method: an exposed method whose name is a bare HTTP verb
    # (`GET`/`POST`/`PUT`/`DELETE`/`PATCH`/`HEAD`/`OPTIONS`/`QUERY`) is
    # always treated as a MethodDispatcher leaf, since that naming only
    # occurs in practice under that dispatcher.
    #
    # KNOWN LIMITATIONS (see PR description for the full writeup):
    #   * Traversal dispatch is method-agnostic in CherryPy — any exposed
    #     method answers any HTTP verb unless the handler itself checks
    #     `cherrypy.request.method`. We report "GET" for these, matching
    #     every other framework-analyzer's "no explicit method" default.
    #   * A required (no-default) parameter on a traversal method is
    #     reported as a synthesized `<name>` path segment appended after
    #     the method's own segment — CherryPy consumes leftover URL
    #     segments positionally, but the literal value is never in the
    #     source. `index`'s required params (rare, and can't be
    #     positionally sourced) fold into query/form instead.
    #   * `default(self, *args)` is reported as a `/*` glob; the
    #     variadic positional args it actually receives aren't enumerable
    #     from static source.
    #   * Only local, statically-resolvable nested router objects are
    #     followed (`attr = SomeClass()` / `attr = some_var` where
    #     `some_var` was itself assigned that way) — dynamic composition
    #     (building the tree from a loop/dict/plugin registry) isn't
    #     followed.

    HTTP_VERB_NAMES = Set{"GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS", "QUERY"}
    # QUERY (RFC 10008) carries a request body like POST/PUT, so it is
    # excluded from the body-less set even though it's a "read" verb.
    NON_BODY_VERBS = Set{"GET", "HEAD", "DELETE", "OPTIONS"}

    MAX_DEPTH      = 8
    REQUEST_FIELDS = {"cherrypy.request.headers" => "header", "cherrypy.request.cookie" => "cookie",
                      "cherrypy.request.json" => "json", "cherrypy.request.params" => "query"}

    class ProjectIndex
      getter class_registry = Hash(::String, Hash(::String, Int32)).new
      getter instance_registry = Hash(::String, Hash(::String, ::String)).new
      getter import_maps = Hash(::String, Hash(::String, Tuple(::String, Int32))).new
      getter source_cache = Hash(::String, ::String).new
      getter lines_cache = Hash(::String, Array(::String)).new
    end

    def analyze
      reg = ProjectIndex.new
      root_calls = [] of Tuple(::String, ::String, ::String, ::String) # {origin_file, definition_base_path, root_expr, prefix}

      each_python_source do |path, current_base_path|
        content = read_file_content(path)
        next unless content.includes?("cherrypy")

        reg.source_cache[path] = content
        lines = content.lines
        reg.lines_cache[path] = lines
        reg.class_registry[path] = collect_classes(lines)
        reg.instance_registry[path] = collect_instance_registry(lines)
        reg.import_maps[path] = find_imported_modules(current_base_path, path, content)

        find_root_calls(lines).each do |root_expr, prefix|
          root_calls << {path, current_base_path, root_expr, prefix}
        end
      rescue e
        @logger.debug "Error analyzing #{path}: #{e}"
      end

      root_calls.each do |origin_file, definition_base_path, root_expr, prefix|
        resolved = resolve_class_ref(root_expr, origin_file, reg)
        next unless resolved
        target_file, target_start_line = resolved

        # A common real-world (and official-tutorial) composition style
        # mounts children onto the root object *after* construction —
        # `root = HomePage(); root.joke = JokePage()` — rather than as
        # class-body attributes. That's a plain module-level statement,
        # outside any class body, so `walk_class`'s own class-body scan
        # never sees it; seed it in explicitly for the root object when
        # `root_expr` is a bare variable reference.
        extra_attr_targets = [] of Tuple(::String, ::String)
        bare_root_var = root_expr.strip
        if !bare_root_var.empty? && !bare_root_var.includes?('(') && !bare_root_var.includes?('.')
          origin_source = reg.source_cache[origin_file]? || read_file_content(origin_file)
          origin_lines = reg.lines_cache[origin_file] ||= origin_source.lines
          extra_attr_targets = collect_external_attr_assignments(origin_lines, bare_root_var)
        end

        visited = Set(::String).new
        walk_class(reg, target_file, target_start_line, Helper.normalize_path(prefix), 0, definition_base_path, visited, extra_attr_targets)
      rescue e
        @logger.debug "Error walking CherryPy root in #{origin_file}: #{e}"
      end

      result
    end

    # --- Root-object discovery -------------------------------------------

    private def find_root_calls(lines : Array(::String)) : Array(Tuple(::String, ::String))
      python_syntax(lines).calls.compact_map do |call|
        next unless call.callee.in?("cherrypy.quickstart", "cherrypy.tree.mount", "cherrypy.Application")
        root = call.argument(0, "root").try(&.value) || next
        prefix = call.argument(1, "script_name").try(&.literal).to_s
        {root, prefix}
      end
    end

    # --- Cross-file class resolution --------------------------------------

    private def resolve_class_ref(ref : ::String, origin_file : ::String, reg : ProjectIndex) : Tuple(::String, Int32)?
      callable = ref.includes?('(') ? ref[0...ref.index!('(')] : ref
      callable = callable.strip
      return if callable.empty?

      current = callable
      hops = 0
      while hops < 5 && !current.includes?('.')
        aliased = reg.instance_registry[origin_file]?.try(&.[current]?)
        break unless aliased
        break if aliased == current
        current = aliased
        hops += 1
      end

      parts = current.split('.')
      return if parts.empty? || parts[0].empty?

      if parts.size == 1
        class_name = parts[0]
        if start_line = reg.class_registry[origin_file]?.try(&.[class_name]?)
          return {origin_file, start_line}
        end
        if imported = reg.import_maps[origin_file]?.try(&.[class_name]?)
          return resolve_class_in_file(imported[0], class_name, reg)
        end
        return
      end

      import_name = parts[0]
      class_name = parts[-1]
      return unless imported = reg.import_maps[origin_file]?.try(&.[import_name]?)
      resolve_class_in_file(imported[0], class_name, reg)
    end

    private def resolve_class_in_file(file_path : ::String, class_name : ::String, reg : ProjectIndex) : Tuple(::String, Int32)?
      return if file_path.empty? || !File.exists?(file_path)

      source = reg.source_cache[file_path] ||= read_file_content(file_path)
      lines = reg.lines_cache[file_path] ||= source.lines
      classes = reg.class_registry[file_path] ||= collect_classes(lines)
      return unless start_line = classes[class_name]?

      {file_path, start_line}
    end

    private def collect_classes(lines : Array(::String)) : Hash(::String, Int32)
      python_syntax(lines).classes.to_h { |klass| {klass.name, klass.row} }
    end

    private def collect_instance_registry(lines : Array(::String)) : Hash(::String, ::String)
      instances = {} of ::String => ::String
      python_syntax(lines).assignments.each do |item|
        next if item.name.includes?('.') || !item.kind.in?("identifier", "call")
        instances[item.name] = item.value.partition('(').first.strip
      end
      instances
    end

    private def collect_external_attr_assignments(lines : Array(::String), receiver : ::String) : Array(Tuple(::String, ::String))
      python_syntax(lines).assignments.compact_map do |item|
        next unless item.name.starts_with?("#{receiver}.") && item.kind.in?("identifier", "call")
        {item.name.lchop("#{receiver}."), item.value}
      end
    end

    private def walk_class(reg : ProjectIndex,
                           file_path : ::String,
                           class_start_line : Int32,
                           url_path : ::String,
                           depth : Int32,
                           definition_base_path : ::String,
                           visited : Set(::String),
                           extra_attr_targets : Array(Tuple(::String, ::String)) = [] of Tuple(::String, ::String))
      return if depth > MAX_DEPTH

      key = "#{file_path}::#{class_start_line}::#{url_path}"
      return unless visited.add?(key)

      source = reg.source_cache[file_path] ||= read_file_content(file_path)
      lines = reg.lines_cache[file_path] ||= source.lines
      return if class_start_line >= lines.size

      syntax = python_syntax(lines)
      expose = ->(row : Int32) { syntax.decorators[row]?.try(&.any?(&.in?("expose", "cherrypy.expose"))) }
      expose_all = expose.call(class_start_line) || syntax.assignments.any? do |item|
        item.scope == class_start_line && item.name == "exposed" && item.value == "True"
      end
      members = syntax.methods_by_scope[class_start_line]? || [] of Noir::PythonSourceIndex::Declaration
      members.each do |member|
        next unless expose.call(member.row) || (expose_all && HTTP_VERB_NAMES.includes?(member.name))
        emit_endpoint(reg, file_path, source, lines, member.row, member.name, url_path, definition_base_path)
      end

      initializer = members.find(&.name.==("__init__")).try(&.row)
      attr_targets = syntax.assignments.compact_map do |item|
        next unless item.kind.in?("identifier", "call")
        if item.scope == class_start_line && !item.name.includes?('.')
          {item.name, item.value}
        elsif initializer && item.scope == initializer && item.name.starts_with?("self.")
          {item.name.lchop("self."), item.value}
        end
      end

      attr_targets.concat(extra_attr_targets)

      attr_targets.each do |attr_name, class_ref|
        next if attr_name == "self"
        resolved = resolve_class_ref(class_ref, file_path, reg)
        next unless resolved
        target_file, target_start_line = resolved

        target_source = reg.source_cache[target_file]? || read_file_content(target_file)
        reg.source_cache[target_file] ||= target_source
        next unless target_source.includes?("expose")

        child_path = Helper.normalized_join(url_path, attr_name)
        walk_class(reg, target_file, target_start_line, child_path, depth + 1, definition_base_path, visited)
      end
    end

    private def emit_endpoint(reg : ProjectIndex,
                              file_path : ::String,
                              source : ::String,
                              lines : Array(::String),
                              def_line : Int32,
                              method_name : ::String,
                              url_path : ::String,
                              definition_base_path : ::String)
      function_definition = parse_function_def(lines, def_line)
      return unless function_definition

      # `p.name.strip.empty?` guards against a `parse_function_def` edge
      # case (shared across every Python analyzer): a multi-line
      # signature whose closing `):` line has leading indentation before
      # `)` — common with a trailing comma before the paren, e.g.
      #   def menu(
      #       self,
      #       base='/',
      #   ):
      # — yields a spurious empty-named trailing parameter.
      call_params = function_definition.params.reject do |p|
        p.name.in?({"self", "cls"}) || p.name.starts_with?('*') || p.name.strip.empty?
      end
      required_names = call_params.select(&.default.strip.empty?).map(&.name)
      optional_names = call_params.reject(&.default.strip.empty?).map(&.name)
      uses_kwargs = function_definition.params.any?(&.name.starts_with?("**"))

      http_method : ::String
      endpoint_path : ::String
      path_param_names : Array(::String)
      folded_query_names : Array(::String)

      if HTTP_VERB_NAMES.includes?(method_name)
        http_method = method_name
        endpoint_path = append_path_params(Helper.normalize_path(url_path), required_names)
        path_param_names = required_names
        folded_query_names = [] of ::String
      elsif method_name == "index"
        http_method = "GET"
        base = Helper.normalize_path(url_path)
        endpoint_path = base == "/" ? "/" : "#{base}/"
        path_param_names = [] of ::String
        folded_query_names = required_names
      elsif method_name == "default"
        http_method = "GET"
        base = Helper.normalize_path(url_path)
        endpoint_path = base == "/" ? "/*" : "#{base}/*"
        path_param_names = [] of ::String
        folded_query_names = [] of ::String
      else
        http_method = "GET"
        endpoint_path = append_path_params(Helper.normalized_join(url_path, method_name), required_names)
        path_param_names = required_names
        folded_query_names = [] of ::String
      end

      body_like = HTTP_VERB_NAMES.includes?(method_name) && !NON_BODY_VERBS.includes?(method_name)
      kwarg_type = body_like ? "form" : "query"

      details = Details.new(PathInfo.new(file_path, def_line + 1))
      endpoint = Endpoint.new(endpoint_path, http_method, details)

      path_param_names.each { |name| endpoint.push_param(Param.new(name, "", "path")) }
      optional_names.each { |name| endpoint.push_param(Param.new(name, "", kwarg_type)) }
      folded_query_names.each { |name| endpoint.push_param(Param.new(name, "", kwarg_type)) }

      function = python_syntax(lines).function_rows[def_line]
      body = function.body
      extract_request_params(body, uses_kwargs, kwarg_type).each { |p| endpoint.push_param(p) }

      push_callees_from(
        endpoint,
        body,
        function.body_row,
        file_path,
        definition_base_path: definition_base_path,
        source: source
      )

      result << endpoint
    end

    private def append_path_params(url : ::String, names : Array(::String)) : ::String
      names.reduce(url) { |acc, name| Helper.normalized_join(acc, "<#{name}>") }
    end

    # `cherrypy.request.*` accessors read inside an exposed handler body.
    # `cherrypy.request.params` is CherryPy's already-merged query+form
    # dict, so it's reported as "query" (matching every other analyzer's
    # convention for an ambiguous combined accessor).
    private def extract_request_params(body : ::String, uses_kwargs : Bool, kwarg_type : ::String) : Array(Param)
      Noir::PythonSourceIndex.parse(body).reads.compact_map do |read|
        type = uses_kwargs && read.receiver == "kwargs" ? kwarg_type : REQUEST_FIELDS[read.receiver]?
        Param.new(read.key, "", type) if type
      end.uniq! { |param| {param.name, param.param_type} }
    end
  end
end
