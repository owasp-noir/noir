require "../../../models/analyzer"
require "../../../miniparsers/dart_callee_extractor"
require "./dart_helper"

module Analyzer::Dart
  # Angel3 (`package:angel3_framework/angel3_framework.dart`) is a
  # full-featured, Express-style Dart server framework. Routes are
  # registered against an `Angel()` instance with a method per verb:
  #
  #   var app = Angel();
  #   app.get('/users', (req, res) => _listUsers(req));
  #   app.post('/users', createUser);
  #   app.all('/health', (req, res) => 'ok');
  #
  # Routes can be grouped under a shared prefix with `group`, whose second
  # argument is a closure receiving a child router:
  #
  #   app.chain([cors()]).group('/api', (router) {
  #     router.get('/version', (req, res) => 'v0');   // GET /api/version
  #   });
  #
  # `group` blocks nest, composing their prefixes. Path captures use the
  # Express-style `:id` syntax, surfaced as `{id}` path params.
  #
  # Routes are bound to variables holding an `Angel()` instance (or an
  # `Angel`-typed parameter) and to the child-router parameter of a
  # `group` closure, so calls on unrelated receivers (e.g. the
  # `package:http` client's `http.get(url)`) are never mistaken for routes.
  #
  # Not yet handled: reflection-based `@Expose` controller classes and the
  # `chain([...]).<verb>(...)` form where the verb is called directly on a
  # `chain(...)` result rather than a bound router variable.
  class Angel3 < Analyzer
    analyzer_for "dart_angel3"

    HTTP_METHOD_MAP = {
      "get"     => "GET",
      "post"    => "POST",
      "put"     => "PUT",
      "patch"   => "PATCH",
      "delete"  => "DELETE",
      "head"    => "HEAD",
      "options" => "OPTIONS",
    }

    # A `group('/prefix', (router) { ... })` block: its composed prefix,
    # the child-router parameter name, and the char range of its closure
    # body (where calls on `param` are scoped to this group).
    alias Group = NamedTuple(prefix: String, param: String, range_start: Int32, range_end: Int32)
    alias GroupIndex = Hash(String, Array(Group))
    # Raw group before prefix composition (also carries the call offset so
    # the enclosing group can be resolved).
    alias RawGroup = NamedTuple(own: String, param: String, range_start: Int32, range_end: Int32, call: Int32)

    def analyze
      include_callee = callees_needed?
      result = [] of Endpoint
      mutex = Mutex.new

      begin
        files = get_files_by_extension(".dart")

        parallel_analyze(files) do |path|
          next unless path.ends_with?(".dart")
          next if Helper.test_path?(path, base_paths)

          content = begin
            read_file_content(path)
          rescue e
            logger.debug "Error reading #{path}: #{e.message}"
            next
          end

          next unless angel_file?(content)

          endpoints = scan_file(content, path, include_callee)
          next if endpoints.empty?

          mutex.synchronize { result.concat(endpoints) }
        end
      rescue e
        logger.debug e
      end

      result
    end

    private def angel_file?(content : String) : Bool
      content.includes?("package:angel3_framework/") ||
        content.includes?("package:angel_framework/") ||
        content.includes?("Angel(")
    end

    private def scan_file(content : String, path : String, include_callee : Bool) : Array(Endpoint)
      index = Noir::DartSourceIndex.new(content)
      groups = index_groups(collect_groups(index))
      top_vars = angel_router_vars(index.code)
      group_params = groups.keys.to_set
      return [] of Endpoint if top_vars.empty? && groups.empty?

      lines = Helper::LineIndex.new(content)
      endpoints = [] of Endpoint
      seen = Set({String, String}).new

      index.calls.each do |call|
        next if call.qualified
        next unless relevant_method?(call.name)
        var = call.receiver
        next unless var && (top_vars.includes?(var) || group_params.includes?(var))
        prefix = prefix_for(var, call.start, groups, top_vars)
        next unless prefix
        handle_call(index, call, prefix, content, lines, path, include_callee, endpoints, seen)
      end

      endpoints
    end

    # The composed prefix a route on `var` at `offset` should carry:
    # the innermost enclosing `group` whose closure parameter is `var`,
    # else "" when `var` is a top-level `Angel` instance.
    private def prefix_for(var : String, offset : Int32, groups : GroupIndex, top_vars : Set(String)) : String?
      if candidates = groups[var]?
        if group = candidates.find { |entry| offset >= entry[:range_start] && offset <= entry[:range_end] }
          return group[:prefix]
        end
      end
      return "" if top_vars.includes?(var)
      nil
    end

    private def relevant_method?(name : String) : Bool
      HTTP_METHOD_MAP.has_key?(name) || name == "all"
    end

    # Variables holding an `Angel()` instance, plus parameters/fields typed
    # `Angel` (so `Future configureServer(Angel app)` is picked up too).
    ANGEL_ASSIGN_REGEX = /(?:^|[;{}=(,\s])(?:final|var|const|late)\s+(?:Angel\s+)?([A-Za-z_]\w*)\s*=\s*(?:await\s+)?Angel\s*\(/
    ANGEL_TYPED_REGEX  = /(?:^|[;{}(,])\s*Angel\s+([A-Za-z_]\w*)/

    private def angel_router_vars(code : String) : Set(String)
      vars = Set(String).new
      code.scan(ANGEL_ASSIGN_REGEX) do |m|
        name = m[1]
        vars << name unless name.empty?
      end
      code.scan(ANGEL_TYPED_REGEX) do |m|
        name = m[1]
        vars << name unless name.empty?
      end
      vars
    end

    private def index_groups(groups : Array(Group)) : GroupIndex
      indexed = GroupIndex.new
      groups.each do |group|
        (indexed[group[:param]] ||= [] of Group) << group
      end
      indexed.each_value do |entries|
        entries.sort_by! { |group| group[:range_end] - group[:range_start] }
      end
      indexed
    end

    # ---------- group() prefix composition ----------

    private def collect_groups(index : Noir::DartSourceIndex) : Array(Group)
      raw = [] of RawGroup
      index.calls.each do |node|
        # The receiver may be the result of app.chain([...]).
        next unless node.name == "group" && (node.receiver || node.target)
        args = index.arguments(node)
        next if args.size < 2
        literal = Helper.extract_string_literal(args[0])
        next unless literal
        param = closure_param(args[1])
        next unless param
        raw << {own: Noir::URLPath.normalize(literal, Noir::URLPath::COLON_OPTIONAL), param: param, range_start: index.argument_starts(node)[1], range_end: node.close, call: node.start}
      end
      raw.map do |g|
        {prefix: composed_prefix(g, raw), param: g[:param], range_start: g[:range_start], range_end: g[:range_end]}
      end
    end

    private def composed_prefix(group : RawGroup, raw : Array(RawGroup)) : String
      prefix = group[:own]
      current = group
      visited = Set(Int32).new
      loop do
        break unless visited.add?(current[:call])
        parent = enclosing_group(current, raw)
        break unless parent
        prefix = Noir::URLPath.join(parent[:own], prefix, :chomp_prefix)
        current = parent
      end
      prefix
    end

    private def enclosing_group(group : RawGroup, raw : Array(RawGroup)) : RawGroup?
      best = nil.as(RawGroup?)
      best_size = Int32::MAX
      raw.each do |candidate|
        next if candidate[:call] == group[:call]
        next unless group[:call] >= candidate[:range_start] && group[:call] <= candidate[:range_end]
        size = candidate[:range_end] - candidate[:range_start]
        if size < best_size
          best = candidate
          best_size = size
        end
      end
      best
    end

    # The child-router parameter name of a `group` closure argument
    # (`(router) { ... }` or `(router) => ...`).
    private def closure_param(arg : String) : String?
      stripped = arg.strip
      return unless stripped.starts_with?('(')
      if m = stripped.match(/\A\(\s*(?:(?:final\s+)?[A-Za-z_]\w*(?:\s*<[^>]+>)?\??\s+)?([A-Za-z_]\w*)/)
        return m[1]
      end
      nil
    end

    # ---------- endpoint construction ----------

    private def handle_call(index : Noir::DartSourceIndex,
                            call : Noir::DartSourceIndex::Call,
                            prefix : String,
                            content : String,
                            lines : Helper::LineIndex,
                            path : String,
                            include_callee : Bool,
                            endpoints : Array(Endpoint),
                            seen : Set({String, String}))
      method = call.name
      args = index.arguments(call)
      return if args.size < 2

      literal = Helper.extract_string_literal(args[0])
      return unless literal
      url = Noir::URLPath.join(prefix, Noir::URLPath.normalize(literal, Noir::URLPath::COLON_OPTIONAL), :chomp_prefix)
      line = lines.line_for(call.open)
      callees = [] of Noir::DartCalleeExtractor::Entry
      if include_callee
        start = index.argument_starts(call)[1]
        callees = Helper.handler_callees(args[1], content, start, path, line)
      end
      verbs = method == "all" ? ANY_ROUTE_HTTP_METHODS : [HTTP_METHOD_MAP[method]]
      verbs.each do |verb|
        next unless seen.add?({verb, url})
        endpoints << Helper.build_endpoint(url, verb, path, line, callees)
      end
    end
  end
end
