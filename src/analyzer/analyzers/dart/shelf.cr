require "../../../models/analyzer"
require "../../../miniparsers/dart_callee_extractor"
require "./dart_helper"

module Analyzer::Dart
  # Shelf (`package:shelf_router/shelf_router.dart`) is the foundational
  # Dart HTTP server library. The `Router` API exposes a method per
  # verb (`router.get`, `router.post`, ...) and a `mount('/prefix',
  # subRouter)` composition primitive. Handlers are typically wired
  # with cascade operators on a fresh `Router()`:
  #
  #   final router = Router()
  #     ..get('/users', _listUsers)
  #     ..post('/users', _createUser)
  #     ..get('/users/<id>', _getUser)
  #     ..mount('/api/v1', apiRouter.call);
  #
  # Direct method calls (`router.get('/foo', _handler)`) and `.all(...)`
  # — which registers a handler against every verb — are also
  # supported. Path captures use angle brackets (`<id>`, `<id|[0-9]+>`)
  # which we surface as `{id}` path params.
  #
  # Mounts are resolved across files: a `Router` variable mounted under
  # `/prefix` contributes its routes (recursively) under that prefix in
  # the parent router. Each top-level router (not mounted anywhere) is
  # emitted as a separate set of endpoints.
  class Shelf < Analyzer
    analyzer_for "dart_shelf"

    HTTP_METHOD_MAP = {
      "get"     => "GET",
      "post"    => "POST",
      "put"     => "PUT",
      "patch"   => "PATCH",
      "delete"  => "DELETE",
      "head"    => "HEAD",
      "options" => "OPTIONS",
    }

    alias RouterKey = Tuple(String, String)

    alias Route = NamedTuple(
      verb: String,
      path: String,
      line: Int32,
      file: String,
      callees: Array(Noir::DartCalleeExtractor::Entry),
      params: Array(Param))

    alias Mount = NamedTuple(prefix: String, child: String)

    alias RouterInfo = NamedTuple(
      routes: Array(Route),
      mounts: Array(Mount))

    def analyze
      include_callee = callees_needed?
      mutex = Mutex.new
      routers = {} of RouterKey => RouterInfo

      begin
        files = get_files_by_extension(".dart")
        known_files = files.to_set

        parallel_analyze(files) do |path|
          next unless path.ends_with?(".dart")
          # Skip `test/` routers — `dart test` fixtures spin up real
          # `Router()` instances that never serve production traffic.
          next if Helper.test_path?(path, base_paths)

          content = begin
            read_file_content(path)
          rescue e
            logger.debug "Error reading #{path}: #{e.message}"
            next
          end

          next unless shelf_file?(content) || shelf_part?(content, path, known_files)

          file_routers = scan_file(content, path, include_callee)
          next if file_routers.empty?

          base_path = configured_base_for(path)
          mutex.synchronize do
            file_routers.each do |name, info|
              key = router_key(base_path, name)
              existing = routers[key]?
              if existing
                routers[key] = {
                  routes: existing[:routes] + info[:routes],
                  mounts: existing[:mounts] + info[:mounts],
                }
              else
                routers[key] = info
              end
            end
          end
        end
      rescue e
        logger.debug e
      end

      assemble_endpoints(routers)
    end

    private def router_key(base_path : String, name : String) : RouterKey
      {base_path, name}
    end

    private def shelf_file?(content : String) : Bool
      return true if content.includes?("package:shelf_router/")
      return true if content.includes?("package:shelf/shelf.dart") && content.includes?("Router(")
      false
    end

    # Generated router parts share the library's imports. Require both
    # directives and keep lookups within the selected sibling files.
    private def shelf_part?(content : String, path : String, files : Set(String)) : Bool
      return false unless path.ends_with?(".g.dart") && content.includes?("Router(")
      part = Noir::DartComments.strip(content)
      match = part.match(/\A\s*part\s+of\s+['"]([\w.-]+\.dart)['"]\s*;/) || return false
      owner = File.join(File.dirname(path), match[1])
      return false unless files.includes?(owner)
      source = read_file_content(owner)
      return false unless shelf_file?(source)
      library = Noir::DartSourceIndex.new(source)
      # A ShelfRouterGenerator mirror would bypass the original class's
      # @RoutePrefix and mount. Its @Route declarations are already read.
      return false if library.calls.any? { |call| call.annotated && (call.name == "Route" || call.receiver == "Route") }
      filename = File.basename(path)
      library.statements.any? do |statement|
        statement.depth == 0 && statement.code.starts_with?("part ") &&
          statement.text.match(/\Apart\s+['"]([^'"]+)['"]\s*;\z/).try(&.[1]) == filename
      end
    end

    # Locate every `Router()` instantiation bound to a variable and
    # collect routes and mounts attached to that router via cascade
    # chains (`..get(...)`) or direct method calls (`router.get(...)`).
    # Operates on a comment-stripped copy of the source whose CHAR offsets
    # (not byte offsets: a blanked multi-byte char becomes one space) line
    # up with the original file. Every per-route char<->byte conversion goes
    # through a `Noir::CharOffsets` table: `String#[]`, `MatchData#begin/end`
    # and `char_index_to_byte_index` are O(offset) on non-ASCII source, so a
    # many-route file was quadratic. `fco` indexes the original source and is
    # nil when callees aren't wanted.
    private def scan_file(content : String,
                          path : String,
                          include_callee : Bool) : Hash(String, RouterInfo)
      result = {} of String => RouterInfo
      index = Noir::DartSourceIndex.new(content)
      co = index.offsets
      fco = include_callee ? (index.source.same?(content) ? co : Noir::CharOffsets.new(content)) : nil
      classes = class_ranges(index)
      defs = {} of String => Int32
      decls = [] of RouterDecl
      index.calls.each do |call|
        defs[call.name] ||= co.byte(call.start) if index.declaration?(call)
        next unless call.name == "Router" && (name = call.assigned)
        owner = enclosing_class(classes, call.start)
        field = !owner.nil? && classes.any? { |range| range[:start] == call.scope }
        decls << {name: name, pos: call.close + 1, owner: owner, field: field}
      end

      decls.each do |decl|
        routes = [] of Route
        mounts = [] of Mount
        index.calls.each do |call|
          next unless relevant_method?(call.name)
          if target = call.target
            next unless call.cascade && index.pairs[target]? == decl[:pos] - 1
          else
            next unless call.receiver == decl[:name]
            next unless call.qualified ? decl[:field] : owning_decl(decls, decl[:name], call.start, classes) == decl
          end
          handle_call(index, call, fco, defs, path, routes, mounts)
        end
        key = decl[:owner] || decl[:name]
        existing = result[key]?
        if existing
          result[key] = {
            routes: existing[:routes] + routes,
            mounts: existing[:mounts] + mounts,
          }
        else
          result[key] = {routes: routes, mounts: mounts}
        end
      end

      # `shelf_router` also supports a code-gen style where handlers are
      # annotated with `@Route.<verb>('/path')` inside a controller class
      # and wired up by a generated `_$ClassRouter`. Surface those too.
      scan_route_annotations(index, fco, path, classes, result)
      result
    end

    # Both @Route.verb(path) and @Route(verb, path).
    private def scan_route_annotations(index : Noir::DartSourceIndex,
                                       fco : Noir::CharOffsets?,
                                       path : String,
                                       classes : Array(ClassRange),
                                       result : Hash(String, RouterInfo))
      cleaned, co = index.source, index.offsets
      prefixes = route_prefixes(index, classes)
      index.calls.each do |call|
        next unless call.annotated && (call.name == "Route" || call.receiver == "Route")
        match_begin, close_paren = call.start, call.close
        args = index.arguments(call)
        next if args.empty?
        verbs, path_arg = annotation_verbs_and_path(call.receiver ? call.name : nil, args)
        next if verbs.empty? || path_arg.nil?

        literal = Helper.extract_string_literal(path_arg)
        next unless literal

        owner = enclosing_class(classes, match_begin)
        prefix = owner ? prefixes[owner]? : nil
        route_path = Noir::URLPath.normalize(literal, Noir::URLPath::ANGLE_PIPE)
        if prefix
          mounted = Noir::URLPath.join(prefix, route_path, :root_child)
          route_path = Noir::URLPath.normalize(mounted, Noir::URLPath::ANGLE_PIPE)
        end

        line = co.line(match_begin)
        callees = fco ? annotation_callees(fco, close_paren, path) : [] of Noir::DartCalleeExtractor::Entry
        params = body_params(cleaned, co.byte(close_paren + 1), cleaned.bytesize)

        key = owner || "@route:#{path}"
        info = result[key]? || {routes: [] of Route, mounts: [] of Mount}
        routes = info[:routes].dup
        verbs.each do |verb|
          routes << {verb: verb, path: route_path, line: line, file: path, callees: callees, params: params}
        end
        result[key] = {routes: routes, mounts: info[:mounts]}
      end
    end

    # `@RoutePrefix('/prefix')` (shelf_router_classes) applies a common
    # prefix to every annotated route in its class.
    private def route_prefixes(index : Noir::DartSourceIndex, classes : Array(ClassRange)) : Hash(String, String)
      prefixes = {} of String => String
      index.calls.each do |call|
        next unless call.annotated && call.name == "RoutePrefix"
        match_begin = call.start
        args = index.arguments(call)
        next if args.empty?
        literal = Helper.extract_string_literal(args[0])
        next unless literal
        # `@RoutePrefix` sits *above* the `class` keyword, so it isn't
        # bracketed by any class body — attribute it to the class whose
        # declaration immediately follows.
        owner = class_after(classes, match_begin)
        prefixes[owner] = Noir::URLPath.normalize(literal, Noir::URLPath::ANGLE_PIPE) if owner
      end
      prefixes
    end

    # The class whose body opens soonest after the given offset — used to
    # bind a leading class annotation (`@RoutePrefix`) to its class.
    private def class_after(ranges : Array(ClassRange), offset : Int32) : String?
      best = nil.as(String?)
      best_start = Int32::MAX
      ranges.each do |r|
        next unless r[:start] >= offset
        if r[:start] < best_start
          best = r[:name]
          best_start = r[:start]
        end
      end
      best
    end

    private def annotation_verbs_and_path(dotted : String?, args : Array(String)) : Tuple(Array(String), String?)
      if dotted
        verb = dotted.downcase
        return {ANY_ROUTE_HTTP_METHODS.dup, args[0]} if verb == "all"
        mapped = HTTP_METHOD_MAP[verb]?
        return {[mapped], args[0]} if mapped
        return {[] of String, nil}
      end

      # `@Route('GET', '/path')` — verb is the first string argument.
      return {[] of String, nil} if args.size < 2
      verb_lit = Helper.extract_string_literal(args[0])
      return {[] of String, nil} unless verb_lit
      verb = verb_lit.downcase
      return {ANY_ROUTE_HTTP_METHODS.dup, args[1]} if verb == "all"
      mapped = HTTP_METHOD_MAP[verb]?
      return {[mapped], args[1]} if mapped
      {[] of String, nil}
    end

    private def annotation_callees(fco : Noir::CharOffsets,
                                   annotation_close : Int32,
                                   path : String) : Array(Noir::DartCalleeExtractor::Entry)
      # annotation_close is a CHAR index; extract_body_after scans by BYTE offset.
      callees_after(fco, fco.byte(annotation_close + 1), path)
    end

    # Callees of the `=>`/`{` body starting at or after BYTE offset `start_b`
    # of the original source, and ending by BYTE offset `limit`.
    private def callees_after(fco : Noir::CharOffsets,
                              start_b : Int32,
                              path : String,
                              limit : Int32 = fco.content.bytesize) : Array(Noir::DartCalleeExtractor::Entry)
      body_info = Noir::DartCalleeExtractor.extract_body_after(fco.content, start_b, limit)
      return [] of Noir::DartCalleeExtractor::Entry unless body_info

      body, body_start, _ = body_info
      Noir::DartCalleeExtractor.callees_for_body(body, path, fco.line(fco.char(body_start)))
    end

    alias ClassRange = NamedTuple(name: String, start: Int32, finish: Int32)

    # A `class`, `mixin` or named `extension` header. `mixin class Foo` is
    # left to its `class` keyword, and unnamed `extension on T` has no name.
    CLASS_HEADER_REGEX = /\b(?:class|mixin|extension(?:\s+type)?)\s+(?!(?:on|class)\b)([A-Za-z_]\w*)/

    private def class_ranges(index : Noir::DartSourceIndex) : Array(ClassRange)
      ranges = [] of ClassRange
      index.code.scan(CLASS_HEADER_REGEX) do |m|
        start = index.code.index('{', m.end(0))
        next unless start && (finish = index.pairs[start]?)
        ranges << {name: m[1], start: start, finish: finish}
      end
      ranges
    end

    # Innermost class whose body brackets the given offset, if any.
    private def enclosing_class(ranges : Array(ClassRange), offset : Int32) : String?
      best = nil.as(String?)
      best_size = Int32::MAX
      ranges.each do |r|
        next unless offset >= r[:start] && offset <= r[:finish]
        size = r[:finish] - r[:start]
        if size < best_size
          best = r[:name]
          best_size = size
        end
      end
      best
    end

    alias RouterDecl = NamedTuple(name: String, pos: Int32, owner: String?, field: Bool)

    # The declaration a `var_name.x(...)` call at `offset` refers to: one in
    # the call's own class (or top level), else a top-level one, else any;
    # among those, the nearest preceding declaration, else the first.
    private def owning_decl(decls : Array(RouterDecl), var_name : String, offset : Int32, classes : Array(ClassRange)) : RouterDecl?
      named = decls.select { |d| d[:name] == var_name }
      scope = enclosing_class(classes, offset)
      candidates = named.select { |d| d[:owner] == scope }
      candidates = named.select { |d| d[:owner].nil? } if candidates.empty?
      candidates = named if candidates.empty?
      candidates.reverse.find { |d| d[:pos] <= offset } || candidates.first?
    end

    private def relevant_method?(name : String) : Bool
      HTTP_METHOD_MAP.has_key?(name) || name.in?("add", "all", "mount")
    end

    private def handle_call(index : Noir::DartSourceIndex,
                            call : Noir::DartSourceIndex::Call,
                            fco : Noir::CharOffsets?,
                            defs : Hash(String, Int32),
                            path : String,
                            routes : Array(Route),
                            mounts : Array(Mount))
      co, method, open_paren, close_paren = index.offsets, call.name, call.open, call.close
      args = index.arguments(call)
      return if args.empty?

      # Router.add(method, route, handler) is also used by code generators.
      explicit = method == "add"
      if explicit
        return unless args.size == 3 && args[0].matches?(/\A[rR]?['"][A-Za-z]+['"]\z/)
        method = Helper.extract_string_literal(args[0]).to_s.downcase
        return unless HTTP_METHOD_MAP.has_key?(method)
        return unless args[1].matches?(/\A[rR]?(?:"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*')\z/m)
        return if args[1].includes?('$') && !args[1].starts_with?('r')
      end
      position = explicit ? 2 : 1
      literal = Helper.extract_string_literal(args[position - 1])
      return unless literal

      line = co.line(open_paren)

      case method
      when "mount"
        return if args.size < 2
        child = extract_mount_child(args[1])
        return unless child
        mounts << {prefix: Noir::URLPath.normalize(literal, Noir::URLPath::ANGLE_PIPE), child: child}
      else
        verbs = method == "all" ? ANY_ROUTE_HTTP_METHODS : [HTTP_METHOD_MAP[method]?].compact
        return if verbs.empty?
        handler_start = index.argument_starts(call)[position]?
        handler = args[position]?
        callees = fco && handler && handler_start ? handler_callees(handler, fco, handler_start, close_paren, path, line) : [] of Noir::DartCalleeExtractor::Entry
        params = handler && handler_start ? handler_params(handler, co, handler_start, close_paren, defs) : [] of Param
        verbs.each do |verb|
          routes << {verb: verb, path: Noir::URLPath.normalize(literal, Noir::URLPath::ANGLE_PIPE), line: line, file: path, callees: callees, params: params}
        end
      end
    end

    # Request inputs the route's handler reads: an inline lambda's body
    # (bounded by the route call), or the body of the same-file function a
    # bare reference (`_echo`, `this._echo`) names.
    private def handler_params(handler_arg : String,
                               co : Noir::CharOffsets,
                               handler_start : Int32,
                               close_paren : Int32,
                               defs : Hash(String, Int32)) : Array(Param)
      stripped = handler_arg.strip
      if stripped.starts_with?('(')
        body_params(co.content, co.byte(handler_start), co.byte(close_paren))
      elsif stripped.matches?(Helper::HANDLER_REFERENCE_REGEX) && (start_b = defs[stripped.split('.').last]?)
        body_params(co.content, start_b, co.content.bytesize)
      else
        [] of Param
      end
    end

    private def body_params(cleaned : String, start_b : Int32, limit : Int32) : Array(Param)
      body_info = Noir::DartCalleeExtractor.extract_body_after(cleaned, start_b, limit)
      body_info ? Helper.request_params(body_info[0]) : [] of Param
    end

    # Best-effort callee extraction for the route handler. Inline lambdas
    # have their body scanned for callees; a plain function reference
    # (Dart can't resolve these cross-file yet) is itself recorded as the
    # single callee so the handler still surfaces in AI context.
    private def handler_callees(handler_arg : String,
                                fco : Noir::CharOffsets,
                                handler_start : Int32,
                                close_paren : Int32,
                                path : String,
                                line : Int32) : Array(Noir::DartCalleeExtractor::Entry)
      stripped = handler_arg.strip

      unless stripped.starts_with?('(')
        return [] of Noir::DartCalleeExtractor::Entry unless stripped.matches?(Helper::HANDLER_REFERENCE_REGEX)
        return [{stripped, path, line}] of Noir::DartCalleeExtractor::Entry
      end

      # The handler begins after the first top-level comma; using its exact
      # start keeps trailing named middleware args outside the extracted body.
      callees_after(fco, fco.byte(handler_start), path, fco.byte(close_paren))
    end

    private def extract_mount_child(arg : String) : String?
      cleaned = arg.strip
      cleaned = cleaned.sub(/\.\s*call\b.*$/, "")
      cleaned = cleaned.sub(/\(.*$/, "")
      cleaned = cleaned.strip
      return if cleaned.empty?
      return unless cleaned.matches?(/\A[A-Za-z_]\w*\z/)
      cleaned
    end

    private def assemble_endpoints(routers : Hash(RouterKey, RouterInfo)) : Array(Endpoint)
      mounted_children = Set(RouterKey).new
      routers.each do |key, info|
        info[:mounts].each { |mnt| mounted_children << router_key(key[0], mnt[:child]) }
      end

      endpoints = [] of Endpoint
      routers.each_key do |key|
        next if mounted_children.includes?(key)
        emit_router(key, "", routers, endpoints, Set(RouterKey).new)
      end

      # Every router was mounted (cycle or stand-alone child files):
      # emit each one as a root to avoid dropping data.
      if endpoints.empty? && !routers.empty?
        routers.each_key do |key|
          emit_router(key, "", routers, endpoints, Set(RouterKey).new)
        end
      end

      endpoints
    end

    private def emit_router(key : RouterKey,
                            prefix : String,
                            routers : Hash(RouterKey, RouterInfo),
                            endpoints : Array(Endpoint),
                            visited : Set(RouterKey))
      return if visited.includes?(key)
      visited.add(key)
      info = routers[key]?
      if info
        info[:routes].each do |route|
          full_path = Noir::URLPath.join(prefix, route[:path], :root_child)
          endpoint = Helper.build_endpoint(full_path, route[:verb], route[:file], route[:line], route[:callees])
          route[:params].each { |param| endpoint.push_param(param) }
          endpoints << endpoint
        end
        info[:mounts].each do |mnt|
          child_prefix = Noir::URLPath.join(prefix, mnt[:prefix], :root_child)
          emit_router(router_key(key[0], mnt[:child]), child_prefix, routers, endpoints, visited)
        end
      end
      visited.delete(key)
    end
  end
end
