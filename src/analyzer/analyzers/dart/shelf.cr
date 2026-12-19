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

    # Crystal recompiles an interpolated regex literal on every evaluation
    # (a full PCRE2 JIT compile); the router-variable matcher interpolates
    # a discovered name (`router`, `app`, ...) that repeats across files,
    # so memoize it per name.
    @direct_call_regexes = Hash(String, Regex).new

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

          next unless shelf_file?(content)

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
      cleaned = Noir::DartComments.strip(content)
      co = Noir::CharOffsets.new(cleaned)
      code_chars = Noir::DartComments.strip(cleaned, mask_literals: true).chars
      source_chars = co.chars
      fco = include_callee ? (cleaned.same?(content) ? co : Noir::CharOffsets.new(content)) : nil
      classes = class_ranges(cleaned, source_chars, code_chars, co)
      defs = function_defs(cleaned, source_chars, code_chars, co)

      decls = [] of RouterDecl
      cleaned.scan(/(?:^|[;{}=(,\s])(?:final|var|const|late)\s+(?:[A-Za-z_][\w<>,\s\?]*\s+)?([A-Za-z_]\w*)\s*=\s*Router\s*\(\s*\)/) do |match|
        next unless Noir::DartComments.code_at?(source_chars, code_chars, co.begin(match, 1))

        var_name = match[1]
        next if var_name.empty?
        end_idx = co.end(match)
        owner = enclosing_class(classes, end_idx)
        # A field sits directly in its class body, not inside a member's braces.
        range = owner ? classes.find { |r| r[:name] == owner && r[:start] <= end_idx && end_idx <= r[:finish] } : nil
        body = range ? co.slice(range[:start] + 1, end_idx) : nil
        field = body ? body.count('{') == body.count('}') : false
        decls << {name: var_name, pos: end_idx, owner: owner, field: field}
      end

      decls.each do |decl|
        var_name = decl[:name]
        end_idx = decl[:pos]
        cascade_end = find_statement_end(code_chars, end_idx)

        routes = [] of Route
        mounts = [] of Mount

        # Cascades attached directly to the `Router()` expression.
        scan_cascades(cleaned, code_chars, co, end_idx, cascade_end, fco, defs, path, routes, mounts)

        # Direct method calls referencing the router variable elsewhere
        # in the file. We scan the cleaned source so refs inside
        # strings or comments are ignored.
        scan_direct_calls(cleaned, source_chars, code_chars, co, decl, decls, classes, fco, defs, path, routes, mounts)

        # A router built inside a class (e.g. a `Router get router =>`
        # getter) is reached from the outside as `ClassName().router`,
        # so key it under the class name — that's what a parent's
        # `mount('/prefix', ClassName().router)` resolves against. The
        # internal local name (`app`, `router`, ...) is only meaningful
        # within the class and would otherwise be emitted, unmounted, as
        # a duplicate root with no prefix.
        key = decl[:owner] || var_name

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
      scan_route_annotations(cleaned, source_chars, code_chars, co, fco, path, classes, result)

      result
    end

    # Matches the official `@Route.<verb>('/path')` annotation and the
    # `shelf_router_classes` `@Route('VERB', '/path')` variant. Capture 1
    # is the dotted verb (nil for the string-arg form).
    ROUTE_ANNOTATION_REGEX = /@Route\s*(?:\.\s*([A-Za-z]+))?\s*\(/
    ROUTE_PREFIX_REGEX     = /@RoutePrefix\s*\(/

    # Collect `@Route...`-annotated handlers, keyed by their enclosing
    # controller class so a parent `mount('/p', Ctrl().router)` lines up.
    private def scan_route_annotations(cleaned : String,
                                       source_chars : Array(Char),
                                       code_chars : Array(Char),
                                       co : Noir::CharOffsets,
                                       fco : Noir::CharOffsets?,
                                       path : String,
                                       classes : Array(ClassRange),
                                       result : Hash(String, RouterInfo))
      prefixes = route_prefixes(cleaned, source_chars, code_chars, co, classes)

      cleaned.scan(ROUTE_ANNOTATION_REGEX) do |m|
        next unless Noir::DartComments.code_at?(source_chars, code_chars, co.begin(m))

        match_begin = co.begin(m)
        open_paren = co.end(m) - 1
        close_paren = Helper.find_matching_paren(cleaned, open_paren, co)
        next unless close_paren

        args = Helper.split_top_level_args(co.slice(open_paren + 1, close_paren))
        next if args.empty?

        verbs, path_arg = annotation_verbs_and_path(m[1]?, args)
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
    private def route_prefixes(cleaned : String,
                               source_chars : Array(Char),
                               code_chars : Array(Char),
                               co : Noir::CharOffsets,
                               classes : Array(ClassRange)) : Hash(String, String)
      prefixes = {} of String => String
      cleaned.scan(ROUTE_PREFIX_REGEX) do |m|
        next unless Noir::DartComments.code_at?(source_chars, code_chars, co.begin(m))

        match_begin = co.begin(m)
        open_paren = co.end(m) - 1
        close_paren = Helper.find_matching_paren(cleaned, open_paren, co)
        next unless close_paren
        args = Helper.split_top_level_args(co.slice(open_paren + 1, close_paren))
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

    # Locate every `class Name { ... }` block (and mixin/extension body) and
    # its byte range so a `Router()` instantiation can be attributed to it.
    private def class_ranges(cleaned : String,
                             source_chars : Array(Char),
                             code_chars : Array(Char),
                             co : Noir::CharOffsets) : Array(ClassRange)
      ranges = [] of ClassRange
      cleaned.scan(CLASS_HEADER_REGEX) do |m|
        next unless Noir::DartComments.code_at?(source_chars, code_chars, co.begin(m, 1))

        name = m[1]
        # DartCalleeExtractor scans/returns BYTE offsets; convert byte->char
        # coming out so the stored ranges stay in CHAR space and line up with
        # the char-based match offsets compared in enclosing_class.
        header_end_b = m.byte_end(0)
        open_b = Noir::DartCalleeExtractor.find_next_code_char(cleaned, '{', header_end_b)
        next unless open_b
        close_b = Noir::DartCalleeExtractor.find_matching_delimiter(cleaned, open_b, '{', '}')
        next unless close_b
        ranges << {name: name, start: co.char(open_b), finish: co.char(close_b)}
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

    private def scan_cascades(cleaned : String,
                              code_chars : Array(Char),
                              co : Noir::CharOffsets,
                              start_idx : Int32,
                              end_idx : Int32,
                              fco : Noir::CharOffsets?,
                              defs : Hash(String, Int32),
                              path : String,
                              routes : Array(Route),
                              mounts : Array(Mount))
      # `String#[]` re-walks from byte 0 on every call once the source
      # contains any multi-byte char, turning this scan O(n^2); index a
      # materialized Array(Char) instead (O(1) per access).
      chars = code_chars
      i = start_idx
      while i < end_idx - 1
        # Match `..name(` while ignoring `...` (spread).
        if chars[i] == '.' && chars[i + 1] == '.' &&
           !(i + 2 < chars.size && chars[i + 2] == '.')
          j = i + 2
          j += 1 if j < chars.size && chars[j] == '?' # `..?name`
          name_start = j
          while j < chars.size && (chars[j].alphanumeric? || chars[j] == '_')
            j += 1
          end
          name = chars[name_start...j].join
          while j < chars.size && chars[j].whitespace?
            j += 1
          end
          if j < chars.size && chars[j] == '(' && relevant_method?(name)
            close_paren = Helper.find_matching_paren(cleaned, j, co)
            if close_paren && close_paren < end_idx
              handle_call(name, co, j, close_paren, fco, defs, path, routes, mounts)
              i = close_paren + 1
              next
            end
          end
        end
        i += 1
      end
    end

    # A `Router()` bound to a variable: its name, the offset just past the
    # declaration, the class it is declared in (nil at top level) and
    # whether it is a field of that class.
    alias RouterDecl = NamedTuple(name: String, pos: Int32, owner: String?, field: Bool)

    private def scan_direct_calls(cleaned : String,
                                  source_chars : Array(Char),
                                  code_chars : Array(Char),
                                  co : Noir::CharOffsets,
                                  decl : RouterDecl,
                                  decls : Array(RouterDecl),
                                  classes : Array(ClassRange),
                                  fco : Noir::CharOffsets?,
                                  defs : Hash(String, Int32),
                                  path : String,
                                  routes : Array(Route),
                                  mounts : Array(Mount))
      var_name = decl[:name]
      # Group 1: a `this.` qualifier; group 2: any other `x.` qualifier.
      pattern = @direct_call_regexes[var_name] ||= /(?:(\bthis\s*\.\s*)|(\.\s*)|(?<![\w$.]))#{Regex.escape(var_name)}\s*\.\s*([a-zA-Z_]\w*)\s*\(/
      cleaned.scan(pattern) do |m|
        next unless Noir::DartComments.code_at?(source_chars, code_chars, co.begin(m, 3))

        method = m[3]
        next unless relevant_method?(method)
        match_end = co.end(m)
        if m[2]?
          # `api.router.get(...)` reaches some object's router field, never a
          # local or top-level variable of that name.
          next unless decl[:field]
        else
          # Two classes (or a class and main()) may each name a local router
          # `router`/`app`; a call belongs only to the declaration in its scope.
          next unless owning_decl(decls, var_name, match_end, classes) == decl
        end
        open_paren = match_end - 1
        close_paren = Helper.find_matching_paren(cleaned, open_paren, co)
        next unless close_paren
        handle_call(method, co, open_paren, close_paren, fco, defs, path, routes, mounts)
      end
    end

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
      HTTP_METHOD_MAP.has_key?(name) || name == "all" || name == "mount"
    end

    private def handle_call(method : String,
                            co : Noir::CharOffsets,
                            open_paren : Int32,
                            close_paren : Int32,
                            fco : Noir::CharOffsets?,
                            defs : Hash(String, Int32),
                            path : String,
                            routes : Array(Route),
                            mounts : Array(Mount))
      return if open_paren >= close_paren
      args_text = co.slice(open_paren + 1, close_paren)
      args = Helper.split_top_level_args(args_text)
      return if args.empty?

      literal = Helper.extract_string_literal(args[0])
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
        handler_start = Helper.first_top_level_comma(co.content, open_paren + 1, close_paren, co).try { |comma| comma + 1 }
        callees = fco && args.size >= 2 && handler_start ? handler_callees(args[1], fco, handler_start, close_paren, path, line) : [] of Noir::DartCalleeExtractor::Entry
        params = args.size >= 2 && handler_start ? handler_params(args[1], co, handler_start, close_paren, defs) : [] of Param
        verbs.each do |verb|
          routes << {verb: verb, path: Noir::URLPath.normalize(literal, Noir::URLPath::ANGLE_PIPE), line: line, file: path, callees: callees, params: params}
        end
      end
    end

    # A named function or method declaration (`Response _echo(Request r) {`,
    # `Future<Response> _list(Request r) async =>`): name to the BYTE offset
    # of its name in the cleaned source. Built once per file so a handler
    # reference is a lookup, not a rescan.
    FUNCTION_DEF_REGEX = /(?<![\w$.])([A-Za-z_$][\w$]*)\s*\([^(){};]*\)\s*(?:async\*?|sync\*)?\s*(?:\{|=>)/

    private def function_defs(cleaned : String,
                              source_chars : Array(Char),
                              code_chars : Array(Char),
                              co : Noir::CharOffsets) : Hash(String, Int32)
      defs = {} of String => Int32
      cleaned.scan(FUNCTION_DEF_REGEX) do |m|
        next unless Noir::DartComments.code_at?(source_chars, code_chars, co.begin(m, 1))

        defs[m[1]] = m.byte_begin(0) unless defs.has_key?(m[1])
      end
      defs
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

    # ---------- Source-string utilities ----------

    # Takes the source as a materialized Array(Char) (see scan_cascades) so
    # this stays O(n) instead of O(n^2) on any source with multi-byte chars.
    private def find_statement_end(chars : Array(Char), start : Int32) : Int32
      depth_paren = 0
      depth_brace = 0
      depth_bracket = 0
      i = start
      in_string = false
      string_quote = '\0'

      while i < chars.size
        c = chars[i]
        if in_string
          if c == '\\' && i + 1 < chars.size
            i += 2
            next
          end
          in_string = false if c == string_quote
          i += 1
          next
        end

        case c
        when '"', '\''
          in_string = true
          string_quote = c
        when '('
          depth_paren += 1
        when ')'
          depth_paren -= 1 if depth_paren > 0
        when '{'
          depth_brace += 1
        when '}'
          depth_brace -= 1 if depth_brace > 0
        when '['
          depth_bracket += 1
        when ']'
          depth_bracket -= 1 if depth_bracket > 0
        when ';'
          return i if depth_paren == 0 && depth_brace == 0 && depth_bracket == 0
        else
          # ignore
        end
        i += 1
      end
      chars.size
    end
  end
end
