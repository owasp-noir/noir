require "../../../models/analyzer"
require "../../../miniparsers/dart_callee_extractor"
require "./dart_helper"

module Analyzer::Dart
  # Alfred (`package:alfred/alfred.dart`) is a minimalist, Express-style
  # Dart server framework. Routes are registered against an `Alfred()`
  # instance with a method per verb:
  #
  #   final app = Alfred();
  #   app.get('/users', (req, res) => _listUsers(req));
  #   app.post('/users', _createUser);
  #   app.get('/users/:id', (req, res) => _getUser(req));
  #   app.all('*', _catchAll);
  #
  # Path captures use Express-style `:id` segments, optionally with a
  # type matcher (`:id:int`, `:date:date`) which we strip down to the
  # `{id}` / `{date}` path-param form. `.all(...)` registers a handler
  # against every verb.
  #
  # Routes are collected per file against the variable bound to an
  # `Alfred()` instance (or a parameter/field typed `Alfred`), so calls
  # on unrelated receivers (e.g. `someMap.get('key')`) are never mistaken
  # for routes.
  class Alfred < Analyzer
    analyzer_for "dart_alfred"

    HTTP_METHOD_MAP = {
      "get"     => "GET",
      "post"    => "POST",
      "put"     => "PUT",
      "patch"   => "PATCH",
      "delete"  => "DELETE",
      "head"    => "HEAD",
      "options" => "OPTIONS",
    }

    def analyze
      include_callee = callees_needed?
      result = [] of Endpoint
      mutex = Mutex.new

      begin
        files = get_files_by_extension(".dart")

        parallel_analyze(files) do |path|
          next unless path.ends_with?(".dart")
          # `test/` fixtures spin up real `Alfred()` instances that never
          # serve production traffic.
          next if Helper.test_path?(path, base_paths)

          content = begin
            read_file_content(path)
          rescue e
            logger.debug "Error reading #{path}: #{e.message}"
            next
          end

          next unless alfred_file?(content)

          endpoints = scan_file(content, path, include_callee)
          next if endpoints.empty?

          mutex.synchronize { result.concat(endpoints) }
        end
      rescue e
        logger.debug e
      end

      result
    end

    # A file participates in Alfred routing if it imports the package,
    # instantiates `Alfred()`, or references the `Alfred` type (route
    # registration often happens in a controller that receives the
    # instance as a constructor field — these files import a barrel that
    # re-exports `package:alfred/`, not the package directly). The real
    # gate is `receiver binding`: nothing is emitted without an `Alfred`
    # instance/typed variable and a verb call.
    private def alfred_file?(content : String) : Bool
      content.includes?("package:alfred/") || content.matches?(/\bAlfred\b/)
    end

    # Discover variables that hold an `Alfred` instance (or a `route()`
    # child), then collect the verb calls (direct or cascade) attached to
    # each. Operates on a comment-stripped copy so offsets in the original
    # line up by character.
    private def scan_file(content : String, path : String, include_callee : Bool) : Array(Endpoint)
      index = Noir::DartSourceIndex.new(content)
      lines = Helper::LineIndex.new(content)
      bindings = Bindings.new
      index.code.scan(ALFRED_TYPED_REGEX) { |m| bind(bindings, m[1], m.begin(0), "") }
      prefixes = {} of Int32 => String
      index.calls.each do |call|
        if call.name == "Alfred"
          prefixes[call.open] = ""
          call.assigned.try { |name| bind(bindings, name, call.start, "") }
        end
      end

      # Fields may reference routers declared later. Revisit only unresolved
      # route calls, stopping at a fixed point even for cyclic bindings.
      pending = index.calls.select { |call| call.name == "route" }
      until pending.empty?
        before = pending.size
        pending.reject! do |call|
          prefix = receiver_prefix(call, bindings, prefixes)
          next false unless prefix
          sub = index.arguments(call).first?.try { |arg| Helper.extract_string_literal(arg) }
          if sub
            child = Noir::URLPath.join(prefix, sub, :require_seam)
            prefixes[call.open] = child
            call.assigned.try { |name| bind(bindings, name, call.start, child) }
          end
          true
        end
        break if before == pending.size
      end

      endpoints = [] of Endpoint
      seen = Set({String, String}).new
      index.calls.each do |call|
        next unless relevant_method?(call.name)
        prefix = receiver_prefix(call, bindings, prefixes)
        next unless prefix
        handle_call(index, call, prefix, content, lines, path, include_callee, endpoints, seen)
      end
      endpoints
    end

    private def receiver_prefix(call : Noir::DartSourceIndex::Call, bindings : Bindings, prefixes : Hash(Int32, String)) : String?
      if target = call.target
        prefixes[target]?
      elsif receiver = call.receiver
        prefix_at(bindings, receiver, call.start)
      end
    end

    # An `Alfred`-typed parameter (`void f(Alfred app)`) or field
    # (`final Alfred app;`), so route registration that reaches `Alfred`
    # through a constructor/parameter is picked up.
    ALFRED_TYPED_REGEX = /(?:[;{}(,]\s*|\b(?:final|late|const|var|required)\s+)Alfred\s+([A-Za-z_]\w*)\b/

    # Router variable → every binding of it, as {offset, raw base prefix}.
    # Top-level `Alfred` instances and `Alfred`-typed parameters bind ""
    # (root); a `route()`-assigned child binds its composed base path. The
    # same name may be rebound in several functions (`final r = app.route(..)`
    # in each), so a use resolves against its nearest preceding binding.
    alias Bindings = Hash(String, Array({Int32, String}))

    private def bind(bindings : Bindings, name : String, pos : Int32, prefix : String)
      return if name.empty?
      (bindings[name] ||= [] of {Int32, String}) << {pos, prefix}
    end

    # Prefix of the binding of `name` nearest before `pos`; a use that
    # precedes every binding (a field declared below its use) takes the first.
    private def prefix_at(bindings : Bindings, name : String, pos : Int32) : String?
      list = bindings[name]?
      return unless list
      before = list.select { |b| b[0] <= pos }
      (before.max_by?(&.[0]) || list.min_by(&.[0]))[1]
    end

    private def relevant_method?(name : String) : Bool
      HTTP_METHOD_MAP.has_key?(name) || name == "all"
    end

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
      route_path = prefix.empty? ? literal : Noir::URLPath.join(prefix, literal, :require_seam)
      url = Noir::URLPath.normalize(route_path, Noir::URLPath::COLON_TYPED)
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
