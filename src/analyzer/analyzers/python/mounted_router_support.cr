require "../../../miniparsers/python_route_extractor_ts"
require "../../engines/python_engine"
require "./python_helper"

module Analyzer::Python
  # Decorator routes on a receiver, plus `parent.<mount>(child, prefix=...)`
  # calls that prefix every route of `child` — the shape AWS Chalice
  # blueprints and Lambda Powertools routers share. The adapter reads one
  # file into a `FileScan`; `emit_mounted_routes` resolves each mount target
  # (same-file name, `from m import router`, or `m.router`) and joins the
  # prefixes. Mounts are one level deep: neither framework nests them.
  module MountedRouterSupport
    record Route, receiver : ::String, path : ::String, methods : Array(::String),
      params : Array(Param), line : Int32, callees : Array(Callee), tags : Array(Tag) = [] of Tag
    # `name` is the mounted variable; `local` when it resolved to this file.
    record Mount, file : ::String, name : ::String, prefix : ::String, local : Bool
    record FileScan, path : ::String, routes : Array(Route), mounts : Array(Mount)

    MOUNT_TARGET_RE = /\A[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)?\z/

    # `<x>.<attribute>(target, ...)` mounts: the target is the first
    # argument or `target_keyword=`, the prefix `prefix_keyword=` or the
    # positional argument at `prefix_index`.
    private def collect_mounts(source : ::String, path : ::String, base_path : ::String, attribute : ::String,
                               target_keyword : ::String, prefix_keyword : ::String, prefix_index : Int32) : Array(Mount)
      mounts = [] of Mount
      return mounts unless source.includes?(attribute)

      imports = mount_imports(base_path, path, source)
      Noir::TreeSitterPythonRouteExtractor.extract_attribute_calls(source, [attribute]).each do |call|
        target = call.keywords[target_keyword]? || call.args[0]?
        prefix, key = call.keywords.has_key?(prefix_keyword) ? {call.keywords[prefix_keyword], prefix_keyword} : {call.args[prefix_index]?, "##{prefix_index}"}
        # A non-literal prefix is a same-file `NAME = "..."` constant or
        # unknown; its source text is never a URL. An f-string's `{NAME}`
        # takes the constant's value when there is one.
        prefix = if call.literals.includes?(key)
                   prefix.try &.gsub(/\{(\w+)\}/) { |whole, m| string_constant(source, m[1]) || whole }
                 else
                   prefix.try { |name| string_constant(source, name) }
                 end
        resolve_mount(target, prefix || "", path, imports).try { |mount| mounts << mount } if target
      end
      mounts
    end

    private def string_constant(source : ::String, name : ::String) : ::String?
      return unless name.matches?(/\A[A-Za-z_]\w*\z/)
      source.match(/^#{name}\s*(?::[^=\n]+)?=\s*[rRuU]?(["'])([^"'\n]*)\1/m).try(&.[2])
    end

    # Imports resolved from the scan base, then from the file's own
    # directory: a Lambda/Chalice app nested below the scan root imports
    # its modules relative to its own source root.
    private def mount_imports(base_path : ::String, path : ::String, source : ::String) : Hash(::String, Tuple(::String, Int32))
      imports = find_imported_modules(base_path, path, source)
      local_base = File.dirname(path)
      return imports if local_base == base_path
      find_imported_modules(local_base, path, source).each do |name, info|
        existing = imports[name]?
        imports[name] = info if existing.nil? || existing[0].empty?
      end
      imports
    end

    private def resolve_mount(target : ::String, prefix : ::String, path : ::String,
                              imports : Hash(::String, Tuple(::String, Int32))) : Mount?
      return unless target.matches?(MOUNT_TARGET_RE)
      head, _, tail = target.partition('.')
      file = imports[head]?.try(&.first)
      if tail.empty?
        return Mount.new(path, head, prefix, true) if file.nil? || file.empty?
        Mount.new(file, head, prefix, false)
      elsif file && !file.empty?
        Mount.new(file, tail, prefix, false)
      end
    end

    # The decorated handler's body (comments stripped, for param scans) and
    # its callees.
    private def handler_body(lines : Array(::String), def_line : Int32, path : ::String,
                             base_path : ::String, source : ::String) : Tuple(::String, Array(Callee))
      return {"", [] of Callee} if def_line < 0
      body = extract_function_body(lines, def_line)
      callees = build_callees_from(body, def_line + 1, path, definition_base_path: base_path, source: source)
      {body.lines.map { |line| strip_python_comment(line) }.join('\n'), callees}
    end

    # `<accessor>.<attr>.get("k")` / `["k"]` reads (also through a local
    # alias of the accessor), typed by `attrs`; a bare `.json_body` read with
    # no keyed access becomes one `body` JSON param.
    # `x.query_params or {}`: Chalice leaves an absent query dict as `None`.
    OR_EMPTY_RE   = /\(\s*((?:\w+\.)*\w+)\s+or\s+\{\s*\}\s*\)/
    ATTR_ALIAS_RE = /\b([A-Za-z_]\w*)\s*=\s*((?:\w+\.)*\w+)\.(\w+)\s*(?:or\s*\{\s*\}\s*)?$/m
    JSON_BODY_RE  = /\b((?:\w+\.)*\w+)\.json_body\b/

    private def request_params(body : ::String, accessor : ::String, alias_re : Regex,
                               attrs : Hash(::String, ::String)) : Array(Param)
      return [] of Param unless body.includes?(accessor)
      readers = [accessor]
      body.scan(alias_re) { |m| readers << m[1] }
      reads_from = ->(receiver : ::String) { readers.any? { |r| receiver == r || receiver.ends_with?(".#{r}") } }
      body = body.gsub(OR_EMPTY_RE, "\\1")
      # `params = app.current_request.query_params`: the alias reads `attr`.
      attr_aliases = {} of ::String => ::String
      body.scan(ATTR_ALIAS_RE) do |m|
        type = attrs[m[3]]?
        attr_aliases[m[1]] = type if type && reads_from.call(m[2])
      end
      params = [] of Param
      body.scan(PythonEngine::DICT_READ_RE) do |m|
        receiver, _, attr = m[1].rpartition('.')
        type = attr_aliases[m[1]]? || (attrs[attr]?.try { |t| t if reads_from.call(receiver) })
        params << Param.new(m[2]? || m[3], "", type) if type
      end
      if body.includes?(".json_body") && params.none? { |p| p.param_type == "json" }
        has_body = false
        body.scan(JSON_BODY_RE) { |match| has_body = true if reads_from.call(match[1]) }
        params << Param.new("body", "", "json") if has_body
      end
      params
    end

    private def emit_mounted_routes(scans : Array(FileScan)) : Nil
      receivers = Hash(::String, Set(::String)).new
      scans.each { |scan| receivers[File.expand_path(scan.path)] = scan.routes.map(&.receiver).to_set }

      prefixes = Hash(Tuple(::String, ::String), Array(::String)).new
      scans.each do |scan|
        scan.mounts.each do |mount|
          file = File.expand_path(mount.file)
          next unless names = receivers[file]?
          # An aliased import (`from m import router as r`) hides the
          # variable's own name: mount every router of that module.
          targets = names.includes?(mount.name) ? [mount.name] : (mount.local ? [] of ::String : names.to_a)
          targets.each { |name| (prefixes[{file, name}] ||= [] of ::String) << mount.prefix }
        end
      end

      scans.each do |scan|
        file = File.expand_path(scan.path)
        scan.routes.each do |route|
          (prefixes[{file, route.receiver}]?.try(&.uniq) || [""]).each do |prefix|
            # Both frameworks serve a mounted "/" at the bare prefix.
            url = route.path == "/" && !prefix.empty? ? Helper.normalize_path(prefix) : Helper.normalized_join(prefix, route.path)
            route.methods.each do |method|
              endpoint = Endpoint.new(url, method, get_filtered_params(method, route.params),
                Details.new(PathInfo.new(scan.path, route.line)))
              route.tags.each { |tag| endpoint.add_tag(tag) }
              route.callees.each { |callee| endpoint.push_callee(callee) }
              result << endpoint
            end
          end
        end
      end
    end
  end
end
