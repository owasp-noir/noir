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

    # The start of a pattern that can match a request path.
    PATH_PATTERN_RE = /\A(?:[\/^(]|\.\*|\\\/)/
    NAME_RE         = /\A[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*\z/
    MAX_NAME_DEPTH  =   32
    MAX_VALUE_SIZE  = 4096

    # Code that can set a name on any module, or on its own, without an
    # assignment that spells the name.
    NAMESPACE_WRITE = /\s*(?:\.\s*(?:update|setdefault|pop|clear|__setitem__)\b|\[[^\]\n]*\]\s*=(?!=))/
    MODULE_WRITE_RE = /\bsetattr\b(?!\s*\()|(?<!super\(\)\.)__setattr__\s*\((?!\s*self\s*,)|(?<!\bself\.)__dict__#{NAMESPACE_WRITE}|\bvars\s*\((?!\s*self\s*\))[^()\n]*\)#{NAMESPACE_WRITE}|\bsys\.modules\s*\[|\b__globals__\b/
    OWN_WRITE_RE    = /(?<![.\w])(?:(?:__)?builtins(?:__)?\s*\.\s*)?(?:exec(?:file)?[ (]|(?:globals|locals)\s*\()/

    # Where a string expression is read. `constant` is set for the value of
    # an assignment, which is decoded; a route keeps its source spelling.
    private record Site, file : ::String, scope : Int32?, row : Int32, depth : Int32 = 0, constant : Bool = false

    @file_content_cache = Hash(::String, ::String).new
    @file_lines_cache = Hash(::String, Array(::String)).new
    @class_line_cache = Hash(::String, Hash(::String, Int32)).new
    @import_modules_cache = Hash(::String, Hash(::String, Tuple(::String, Int32))).new
    @pattern_consts_cache = Hash(::String, Hash(::String, ::String)).new
    @index_cache = Hash(::String, Noir::PythonSourceIndex).new
    @rebindings_cache = Hash(::String, Array(Noir::TornadoRoutes::Rebinding)).new
    @stale_consts_cache = Hash(::String, Set(::String)).new
    @bound_names = Hash(::String, Set(Tuple(Int32?, ::String))).new
    @strict = false
    @bound_values = Hash(Tuple(::String, Int32?, ::String), ::String?).new
    @outside_writes = Hash(::String, Bool).new
    private getter? module_writes : Bool { python_source_files.any? { |path| memoized_file_content(path).matches?(MODULE_WRITE_RE) } }
    private getter? path_writes : Bool { python_source_files.any? { |path| memoized_file_content(path).includes?("sys.path") } }

    def analyze
      endpoints = [] of Endpoint
      python_source_files.each do |path|
        source = memoized_file_content(path)
        tornado_free = !source.includes?("tornado")
        next unless source.includes?('[') || source.includes?("Application")
        seen = Set(Tuple(::String, ::String)).new
        Noir::TornadoRoutes.extract(source).each do |entry|
          next if tornado_free && !tornado_module_handler?(path, entry.handler)
          pattern = route_pattern(path, entry) || next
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

    # A pattern written as one literal is always a route. Any other
    # expression is one only when each operand has a known value. A name
    # inside an f-string or `%` text can stay a `{name}` placeholder in both.
    private def route_pattern(file_path : ::String, entry : Noir::TornadoRoutes::Route) : ::String?
      # Row 0 of the module sees no binding.
      site = entry.nested ? Site.new(file_path, nil, 0) : Site.new(file_path, entry.scope, entry.row)
      return evaluate(entry.expr, site, lenient: true) if entry.pattern
      evaluate(entry.expr, site).try { |value| value if value.matches?(PATH_PATTERN_RE) }
    end

    # The decoded value `expr` is certain to have, for another adapter. Unlike a
    # Tornado pattern, it has none if a part has none.
    protected def certain_value(expr : Noir::TornadoRoutes::Expr, path : ::String, scope : Int32?, row : Int32) : ::String?
      @strict = true
      evaluate(expr, Site.new(path, scope, row, constant: true))
    end

    private def evaluate(expr : Noir::TornadoRoutes::Expr, site : Site, lenient : Bool = false) : ::String?
      case expr.kind
      in .name?
        resolve_name(expr.text, site)
      in .concat?
        expr.parts.join { |part| evaluate(part, site) || return }
      in .literal?
        prefix = expr.prefix.downcase
        text = (site.constant ? expr.value : expr.text) || return
        return text if !prefix.includes?('f') && (lenient || !prefix.includes?('b'))
        return if prefix.includes?('b')
        return text.gsub(/\{([A-Za-z_][\w.]*)\}/) { |field, m| name_value(m[1], site, lenient) || field } if lenient
        text.gsub(/\{\{|\}\}|\{[^{}]*\}|[{}]/) do |field|
          next field[0].to_s if field.in?("{{", "}}")
          name = field.strip("{}")
          return unless name.matches?(NAME_RE)
          resolve_name(name, site) || (@strict ? return : field)
        end
      in .format?
        text = evaluate(expr.parts[0], site, lenient) || return
        names = expr.text.strip.lchop('(').rchop(')').split(',').map(&.strip).reject(&.empty?)
        return unless lenient || (names.all?(&.matches?(NAME_RE)) && text.count('%') == names.size && text.scan("%s").size == names.size)
        slot = -1
        text.gsub("%s") do |placeholder|
          slot += 1
          next placeholder unless name = names[slot]?
          name_value(name, site, lenient) || (@strict ? return : "{#{name.split('.').last.lchop('_')}}")
        end
      end
    end

    private def name_value(name : ::String, site : Site, lenient : Bool) : ::String?
      resolve_name(name, site) || (pattern_const(name, site) if lenient)
    end

    # The value `name` has where it is read, nil unless one binding decides it.
    private def resolve_name(name : ::String, site : Site) : ::String?
      return if site.depth > MAX_NAME_DEPTH || !name.matches?(NAME_RE)
      owner, dot, attribute = name.rpartition('.')
      key = dot.empty? ? name : owner
      index = source_index(site.file)
      head = key.partition('.')[0]
      return if head != key && (index.visible_binding(head, site.scope, site.row) || binding_scope(site.file, head, site.scope))
      binding = index.visible_binding(key, site.scope, site.row)
      # A function can read a module name bound below it.
      return if binding.is_a?(Symbol) || (binding.nil? && site.scope.nil?)
      scope = binding_scope(site.file, key, site.scope)
      return bound_value(site.file, scope, name, site.depth) if dot.empty?
      binding = sole_binding(site.file, scope, key)
      return unless binding.is_a?(Noir::PythonSourceIndex::Import)
      target = imported_symbol(site.file, binding.target)
      bound_value(target[0], nil, attribute, site.depth) if target && target[1].empty?
    end

    # The innermost function or class that binds `name`, nil for the module.
    # A class body's names are not visible in its methods.
    protected def binding_scope(file_path : ::String, name : ::String, scope : Int32?) : Int32?
      index = source_index(file_path)
      while scope
        owner = index.function_rows[scope]? || index.class_rows[scope]? || return
        return scope if owner.params.any?(&.name.lstrip('*').==(name)) || bound?(file_path, scope, name)
        scope = owner.scope
        while scope && (outer = index.class_rows[scope]?)
          scope = outer.scope
        end
      end
    end

    private def bound?(file_path : ::String, scope : Int32?, name : ::String) : Bool
      @bound_names.fetch(file_path) do
        index = source_index(file_path)
        records = {index.assignments, index.imports, index.functions, index.classes, rebindings(file_path).reject(&.declared)}
        @bound_names[file_path] = records.flat_map { |list| list.map { |record| {record.scope, record.name} } }.to_set
      end.includes?({scope, name})
    end

    # The value of the only binding of `name` in `scope`: an unconditional
    # assignment of a string expression, or an import of one.
    private def bound_value(file_path : ::String, scope : Int32?, name : ::String, depth : Int32) : ::String?
      key = {file_path, scope, name}
      return @bound_values[key] if @bound_values.has_key?(key)
      @bound_values[key] = nil # a cycle has no value
      binding = sole_binding(file_path, scope, name)
      if binding.is_a?(Noir::PythonSourceIndex::Import)
        target = imported_symbol(file_path, binding.target)
        value = bound_value(target[0], nil, target[1], depth + 1) if target && !target[1].empty? && depth <= MAX_NAME_DEPTH
      elsif binding && !binding.conditional
        value = Noir::TornadoRoutes.expression(binding.value).try do |expr|
          evaluate(expr, Site.new(file_path, scope, binding.row, depth + 1, constant: true))
        end
      end
      @bound_values[key] = value if value && value.bytesize <= MAX_VALUE_SIZE
    end

    # Whether a scanned source can set `name` on a module, as in
    # `conf.BASE = value`. Any owner but the current object counts.
    private def set_from_outside?(name : ::String) : Bool
      return true if module_writes?
      return @outside_writes[name] if @outside_writes.has_key?(name)
      @outside_writes[name] = python_source_files.any? do |path|
        next unless {name, "setattr"}.any? { |word| memoized_file_content(path).includes?(word) }
        index = source_index(path)
        writes = (index.assignments + rebindings(path)).map(&.name)
        index.calls.each do |call|
          writes << "#{call.args[0]?.try(&.value)}.#{call.args[1]?.try(&.literal) || name}" if call.name == "setattr"
        end
        writes.any? do |written|
          owner, _, attribute = written.rpartition('.')
          attribute.strip == name && !owner.in?("", "self", "cls")
        end
      end
    end

    # The only binding of `name` in `scope`, nil when anything else can bind it.
    private def sole_binding(file_path : ::String, scope : Int32?, name : ::String)
      index = source_index(file_path)
      found = (index.assignments + index.imports).select { |record| record.scope == scope && record.name == name }
      return if found.size != 1
      first = found[0]
      return if {index.functions, index.classes}.any? { |records| records.any? { |record| record.scope == scope && record.name == name } }
      head = name.partition('.')[0]
      return if scope.nil? && (set_from_outside?(head) || memoized_file_content(file_path).matches?(OWN_WRITE_RE))
      # `*` can replace an earlier value, or be the value if an import is skipped.
      return if rebindings(file_path).any? do |item|
                  next item.name == head if item.declared
                  item.scope == scope && (item.name == name || (item.name == "*" && (item.row >= first.row || first.is_a?(Noir::PythonSourceIndex::Import))))
                end
      first
    end

    # The `{file, name}` an import of `target` reads; the name is empty for a
    # module. A name the package binds comes before its submodule.
    protected def imported_symbol(file_path : ::String, target : ::String) : Tuple(::String, ::String)?
      module_name, dot, original = target.rpartition('.')
      return if set_from_outside?(original)
      unless dot.empty?
        package = module_file(file_path, module_name)
        return if package.is_a?(Symbol)
        if package
          return {package, original} if File.basename(package) != "__init__.py" || {original, "*"}.any? { |name| bound?(package, nil, name) }
          return if memoized_file_content(package).matches?(/__getattr__|__path__/)
          # `import a.b.c` reads `b` from `a` in the same way.
          return if module_name.lstrip('.').includes?('.') && imported_symbol(file_path, module_name).try(&.[1]) != ""
        end
        module_name += "." unless module_name.ends_with?('.')
      end
      file = module_file(file_path, "#{module_name}#{original}")
      {file, ""} if file.is_a?(::String)
    end

    # The scanned file of a module, `:unknown` when several files fit. An
    # absolute name is read from the directories above the importing file.
    protected def module_file(file_path : ::String, module_name : ::String) : ::String | Symbol?
      locator = CodeLocator.instance
      path = module_name.lstrip('.').gsub('.', '/')
      dots = module_name.size - path.size
      if dots > 0
        directory = File.dirname(file_path)
        (dots - 1).times { directory = File.dirname(directory) }
        return locator.source_path?(File.join(directory, "__init__.py")) if path.empty?
        found = {"#{path}/__init__.py", "#{path}.py"}.compact_map { |name| locator.source_path?(File.join(directory, name)) }
      else
        found = {"#{path}/__init__.py", "#{path}.py"}.flat_map do |name|
          locator.files_by_basename(File.basename(name)).select { |file| "/#{file}".ends_with?("/#{name}") }
        end
        above, other = found.partition { |file| "/#{file_path}".starts_with?("/#{file}".rpartition("/#{path}")[0] + "/") }
        return :unknown if !other.empty? && (above.empty? || path_writes?)
        found = above
      end
      found.size > 1 ? :unknown : found.first?
    end

    # The module constant to show for a name in a literal pattern whose value
    # at the route is not certain, such as one imported in a `try`. Nil when
    # the constant is known not to be that value.
    private def pattern_const(name : ::String, site : Site) : ::String?
      file = site.file
      imports = source_index(file).imports.select(&.name.==(name))
      scope = binding_scope(file, name, site.scope)
      return if scope && imports.none?(&.scope.==(scope))
      unless pattern_consts(file).has_key?(name)
        return if imports.any? { |item| item.target.split('.').last != name }
        file = (resolve_imports(file)[name]? || return)[0]
      end
      pattern_consts(file)[name]? unless stale_consts(file).includes?(name)
    end

    # Module names whose first value is replaced for certain (`+=`, a loop
    # target), and names built from one. A conditional assignment or a `global`
    # in a function may not run, so the first value stays the one to show.
    private def stale_consts(file_path : ::String) : Set(::String)
      @stale_consts_cache[file_path] ||= begin
        names = rebindings(file_path).select { |item| item.scope.nil? && item.declared.nil? }.map(&.name).to_set
        source_index(file_path).assignments.select(&.scope.nil?).each do |item|
          next if names.empty?
          used = Noir::TornadoRoutes.expression(item.value).try(&.names) || [] of ::String
          names << item.name if used.any? { |name| names.includes?(name) }
        end
        names
      end
    end

    protected def source_index(file_path : ::String) : Noir::PythonSourceIndex
      @index_cache[file_path] ||= Noir::PythonSourceIndex.parse(memoized_file_content(file_path))
    end

    protected def rebindings(file_path : ::String) : Array(Noir::TornadoRoutes::Rebinding)
      @rebindings_cache[file_path] ||= Noir::TornadoRoutes.rebindings(memoized_file_content(file_path))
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
