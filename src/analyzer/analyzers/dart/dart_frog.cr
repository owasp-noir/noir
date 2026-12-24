require "../../../models/analyzer"
require "../../../miniparsers/dart_callee_extractor"
require "./dart_helper"

module Analyzer::Dart
  # Dart Frog is a filesystem-routed framework. Routes live under
  # `routes/` and the URL is derived from the directory layout:
  #
  #   routes/index.dart                 → /
  #   routes/about.dart                 → /about
  #   routes/users/index.dart           → /users
  #   routes/users/[id].dart            → /users/{id}
  #   routes/users/[id]/posts.dart      → /users/{id}/posts
  #
  # Each route file exports an `onRequest(RequestContext, ...)` handler.
  # Method dispatch happens inside that handler — typically a switch on
  # `context.request.method` against `HttpMethod.<verb>` constants. We
  # surface the verbs we can see referenced in the file and fall back
  # to the standard set when the file looks like a catch-all (no
  # explicit `HttpMethod.*` references).
  #
  # `_middleware.dart` and other underscore-prefixed Dart files are
  # framework plumbing — not user-facing routes — and skipped.
  class DartFrog < Analyzer
    analyzer_for "dart_frog"

    HTTP_METHOD_MAP = {
      "get"     => "GET",
      "post"    => "POST",
      "put"     => "PUT",
      "delete"  => "DELETE",
      "patch"   => "PATCH",
      "head"    => "HEAD",
      "options" => "OPTIONS",
    }

    FALLBACK_METHODS = ["GET", "POST", "PUT", "DELETE", "PATCH"]
    alias MethodBranch = NamedTuple(body: String, start_index: Int32, end_index: Int32)
    alias MethodSwitch = NamedTuple(body: String, start_index: Int32, end_index: Int32)

    # Every Dart Frog route file exports an `onRequest` handler — either a
    # function (`Response onRequest(...)`, `Future<Response> onRequest(...)`)
    # or the assignment form (`Handler onRequest = ...`). A `.dart` file
    # under a `routes/` directory that lacks it is not a server route. This
    # matters for full-stack monorepos, where a Flutter client commonly
    # keeps its UI navigation under `lib/.../routes/` — those widget files
    # must not be reported as HTTP endpoints.
    ON_REQUEST_ASSIGNMENT_REGEX = /\b(?:[A-Za-z_]\w*(?:\s*<[^;{}]*>)?\??\s+|(?:final|var|late|const)\s+)onRequest\s*=/
    # Crystal recompiles an interpolated regex literal on every evaluation
    # (a full PCRE2 JIT compile) — precompile the fixed verb probes once
    # at load time instead of per handler file.
    HTTP_METHOD_PATTERNS = HTTP_METHOD_MAP.map do |dart_name, verb|
      {verb, /HttpMethod\.#{dart_name}\b/}
    end

    def analyze
      include_callee = callees_needed?
      result = [] of Endpoint
      mutex = Mutex.new

      begin
        files = get_files_by_extension(".dart")

        parallel_analyze(files) do |path|
          next unless path.ends_with?(".dart")

          # Dart Frog mirrors the route tree under `test/routes/`; those
          # are mock handlers exercised by `dart test`, never live routes.
          next if Helper.test_path?(path, base_paths)

          # Scan-base-relative, never absolute: `String#index` takes the
          # FIRST occurrence, so a same-named directory above the scan base
          # won outright and the derived URL changed with the checkout path.
          scoped = base_relative_path(path)
          idx = scoped.index("/routes/")
          next if idx.nil?

          relative = scoped[(idx + "/routes/".size)..-1]
          leaf = File.basename(relative)
          next if leaf.starts_with?("_") # `_middleware.dart` and other plumbing

          url = url_for(relative)

          content = begin
            read_file_content(path)
          rescue e
            logger.debug "Error reading #{path}: #{e.message}"
            next
          end

          # Only files exporting an `onRequest` handler are Dart Frog
          # routes; skip a Flutter client's `routes/` UI files and any
          # other non-route `.dart` that happens to live under `routes/`.
          index = Noir::DartSourceIndex.new(content)
          cleaned = index.source
          handler = index.calls.find { |call| call.name == "onRequest" && !call.scope && index.declaration?(call) }
          assignment = index.code.match(ON_REQUEST_ASSIGNMENT_REGEX) unless handler
          if handler
            start = handler.start
            body_offset = handler.close + 1
          elsif assignment
            start = assignment.begin(0)
            body_offset = assignment.end(0)
          else
            next
          end
          line = index.offsets.line(start)
          start_byte = index.offsets.byte(body_offset)
          body_info = Noir::DartCalleeExtractor.extract_body_after(cleaned, start_byte)
          # A `dart_frog_web_socket` route upgrades an HTTP GET; it does
          # not serve the other verbs, so narrow it to GET (rather than the
          # fall-back verb set) and mark the protocol as WebSocket.
          websocket = index.calls.any? { |call| call.name == "webSocketHandler" }
          handler_body = body_info.try(&.[0])
          dispatch_source = handler_body || cleaned
          methods = websocket ? ["GET"] : detect_methods(dispatch_source)
          # Follow each method arm into its in-file handler when the
          # `onRequest` dispatch is recognizable. This keeps inputs read by
          # `_put` off a separate DELETE endpoint; the handler body remains
          # the fallback scope when its dispatch form is not recognizable.
          params_by_method = request_params_by_method(index, methods, handler_body)
          fallback_params = params_by_method ? [] of Param : Helper.request_params(dispatch_source)
          body_verbs = methods.any? { |verb| verb != "GET" && verb != "HEAD" }
          callees = [] of Noir::DartCalleeExtractor::Entry
          if include_callee
            if assignment
              end_byte = Noir::DartCalleeExtractor.find_next_code_char(cleaned, ';', start_byte) || cleaned.bytesize
              rhs = cleaned.byte_slice(start_byte, end_byte - start_byte).strip
              callees = assignment_callees(rhs, path, line)
            elsif body_info
              start_line = Noir::DartCalleeExtractor.line_number_for(cleaned, body_info[1])
              callees = Noir::DartCalleeExtractor.callees_for_body(body_info[0], path, start_line)
            end
          end
          mutex.synchronize do
            methods.each do |verb|
              endpoint = build_endpoint(url, verb, path, line, callees, websocket)
              method_params = params_by_method ? params_by_method[verb]? || [] of Param : fallback_params
              method_params.each do |param|
                next if params_by_method.nil? && body_verbs && (verb == "GET" || verb == "HEAD") && (param.param_type == "json" || param.param_type == "form")
                endpoint.push_param(param)
              end
              result << endpoint
            end
          end
        end
      rescue e
        logger.debug e
      end

      result
    end

    private def build_endpoint(url : String,
                               verb : String,
                               path : String,
                               line : Int32,
                               callees : Array(Noir::DartCalleeExtractor::Entry) = [] of Noir::DartCalleeExtractor::Entry,
                               websocket : Bool = false) : Endpoint
      endpoint = Endpoint.new(url, verb)
      endpoint.protocol = "ws" if websocket
      endpoint.details = Details.new(PathInfo.new(path, line))
      Noir::URLPath.add_params(endpoint, url, Noir::URLPath::BRACE_WORD)
      Noir::DartCalleeExtractor.attach_to(endpoint, callees)
      endpoint
    end

    private def assignment_callees(rhs : String, path : String, line : Int32) : Array(Noir::DartCalleeExtractor::Entry)
      # A bare (possibly dotted) handler reference assigned to `onRequest`.
      return [{rhs, path, line}] of Noir::DartCalleeExtractor::Entry if rhs.matches?(Helper::HANDLER_REFERENCE_REGEX)
      Noir::DartCalleeExtractor.callees_for_body(rhs, path, line)
    end

    # Filesystem path → URL pattern. Drops the `.dart` extension,
    # collapses `/index` into the parent, and translates `[id]`
    # to `{id}`.
    private def url_for(relative : String) : String
      stripped = relative.ends_with?(".dart") ? relative[0..-".dart".size - 1] : relative
      segments = stripped.split("/").reject(&.empty?).map { |seg| Noir::URLPath.bracket_segment(seg) }
      url = "/" + segments.join("/")
      url = url.sub(/\/index$/, "")
      url = "/" if url.empty?
      url
    end

    # Matches `case HttpMethod.<verb>:` clauses inside a method switch.
    CASE_METHOD_REGEX       = /\bcase\s+HttpMethod\.([a-z]+)\s*:/
    EXPRESSION_METHOD_REGEX = /HttpMethod\.([a-z]+)\s*=>/
    DEFAULT_METHOD_REGEX    = /\bdefault\s*:/

    # A clause body that rejects the verb: `methodNotAllowed`,
    # `MethodNotAllowedResponse()`, or a literal `405` status code passed
    # positionally (`Response(405)`) or by name (`statusCode: 405`). We
    # deliberately avoid a bare `405` so an unrelated `{'code': 405}` in a
    # real handler body can't be mistaken for a rejection.
    METHOD_NOT_ALLOWED_REGEX = /methodNotAllowed|MethodNotAllowed|statusCode\s*:\s*405|\(\s*405\b/

    private def detect_methods(cleaned : String) : Array(String)
      verbs = [] of String
      code = Noir::DartComments.strip(cleaned, mask_literals: true)
      HTTP_METHOD_PATTERNS.each do |verb, method_pattern|
        # Dart Frog exposes verbs as `HttpMethod.<lowercase>` constants.
        # Both `==` comparison and `case`/`switch` patterns reach here.
        verbs << verb if code.matches?(method_pattern)
      end
      return FALLBACK_METHODS if verbs.empty?

      # `onRequest` is invoked for every verb, so handlers commonly list
      # the verbs they *don't* support in fall-through `case` clauses that
      # return `methodNotAllowed`. Those are not real endpoints — drop
      # them so we don't over-report.
      rejected = rejected_verbs(code)
      kept = verbs.reject { |v| rejected.includes?(v) }
      kept.empty? ? verbs.uniq : kept.uniq
    end

    # Returns per-verb request params when every emitted method has a branch
    # in the `onRequest` switch. Aliases declared in the dispatch body need
    # lexical scope tracking, so keep those on the conservative file-wide path.
    private def request_params_by_method(index : Noir::DartSourceIndex,
                                         methods : Array(String),
                                         body : String? = nil) : Hash(String, Array(Param))?
      return unless body
      return if body.matches?(Helper::QUERY_ALIAS_REGEX) || body.matches?(Helper::JSON_ALIAS_REGEX)

      method_switch = method_switch_body(body)
      return unless method_switch
      branches = request_method_branches(method_switch)
      return if branches.empty?
      return unless methods.all? { |verb| branches.has_key?(verb) }

      common_params = Helper.request_params(mask_method_switch(body, method_switch))
      handler_calls = branches.values.flat_map { |branch| local_handler_calls(branch[:body]) }.uniq!
      function_bodies = local_function_bodies(index, handler_calls)
      methods.each_with_object({} of String => Array(Param)) do |verb, result|
        branch = branches[verb]?
        next unless branch

        params = Helper.request_params(branch[:body])
        params.concat(local_handler_params(branch[:body], function_bodies))
        params.concat(common_params)
        result[verb] = unique_params(params)
      end
    end

    private def method_switch_body(body : String) : MethodSwitch?
      index = Noir::DartSourceIndex.new(body)
      index.calls.each do |call|
        next unless call.name == "switch"
        open = index.code.index('{', call.close + 1)
        next unless open && (end_index = index.pairs[open]?)
        start_index = open + 1
        switch_body = index.offsets.slice(start_index, end_index)
        next unless switch_body.matches?(CASE_METHOD_REGEX) || switch_body.matches?(EXPRESSION_METHOD_REGEX)
        return {body: switch_body, start_index: start_index, end_index: end_index}
      end

      nil
    end

    private def request_method_branches(method_switch : MethodSwitch) : Hash(String, MethodBranch)
      statements = statement_method_branches(method_switch[:body], method_switch[:start_index])
      statements.empty? ? expression_method_branches(method_switch[:body], method_switch[:start_index]) : statements
    end

    private def statement_method_branches(body : String, base_index : Int32 = 0) : Hash(String, MethodBranch)
      clauses = [] of {String, Int32, Int32}
      code = Noir::DartComments.strip(body, mask_literals: true)
      code.scan(CASE_METHOD_REGEX) do |match|
        verb = HTTP_METHOD_MAP[match[1]]?
        match_begin = match.begin(0)
        body_start = match.end(0)
        next unless verb && match_begin && body_start
        clauses << {verb, match_begin, body_start}
      end

      branches = {} of String => MethodBranch
      pending = [] of {String, Int32, Int32}
      clauses.each_with_index do |clause, index|
        pending << clause
        limit = index + 1 < clauses.size ? clauses[index + 1][1] : body.size
        branch = method_clause_body(body, code, clause[2], limit, base_index)
        next unless branch
        next if branch[:body].strip.empty?

        pending.each { |pending_clause| branches[pending_clause[0]] = branch }
        pending.clear
      end
      branches
    end

    private def expression_method_branches(body : String, base_index : Int32 = 0) : Hash(String, MethodBranch)
      arms = [] of {String, Int32, Int32}
      code = Noir::DartComments.strip(body, mask_literals: true)
      code.scan(EXPRESSION_METHOD_REGEX) do |match|
        verb = HTTP_METHOD_MAP[match[1]]?
        arm_begin = match.begin(0)
        arm_body_start = match.end(0)
        next unless verb && arm_begin && arm_body_start
        arms << {verb, arm_begin, arm_body_start}
      end

      branches = {} of String => MethodBranch
      arms.each_with_index do |arm, index|
        limit = index + 1 < arms.size ? arms[index + 1][1] : body.size
        arm_end = Helper.first_top_level_comma(code, arm[2], limit) || limit
        branches[arm[0]] = {
          body:        body[arm[2]...arm_end],
          start_index: base_index + arm[2],
          end_index:   base_index + arm_end,
        }
      end
      branches
    end

    private def method_clause_body(body : String,
                                   code : String,
                                   start_index : Int32,
                                   limit : Int32,
                                   base_index : Int32 = 0) : MethodBranch?
      slice = body[start_index...limit]
      code_slice = code[start_index...limit]
      # `limit` is already the next method case. Don't stop at every `}`:
      # a handler branch may have nested `if`/closure blocks before its
      # actual handler call.
      if match = code_slice.match(DEFAULT_METHOD_REGEX)
        cut = match.begin(0)
        return unless cut
        return {
          body:        slice[0...cut],
          start_index: base_index + start_index,
          end_index:   base_index + start_index + cut,
        }
      end

      {body: slice, start_index: base_index + start_index, end_index: base_index + limit}
    end

    private def mask_method_switch(body : String, method_switch : MethodSwitch) : String
      chars = body.chars
      (method_switch[:start_index]...method_switch[:end_index]).each do |index|
        chars[index] = ' ' unless chars[index] == '\n'
      end
      chars.join
    end

    private def local_function_bodies(source : Noir::DartSourceIndex, requested_names : Array(String)) : Hash(String, String)
      bodies = {} of String => String
      return bodies if requested_names.empty?

      declarations = {} of String => Int32
      source.calls.each do |call|
        declarations[call.name] = call.close if source.declaration?(call)
      end
      return bodies unless requested_names.any? { |name| declarations.has_key?(name) }

      offsets = source.offsets
      pending = requested_names.dup
      visited = Set(String).new
      index = 0
      while index < pending.size
        name = pending[index]
        index += 1
        next unless visited.add?(name)
        close_paren = declarations[name]?
        next unless close_paren
        body_info = Noir::DartCalleeExtractor.extract_body_after(source.source, offsets.byte(close_paren + 1))
        if body_info
          bodies[name] = body_info[0]
          pending.concat(local_handler_calls(body_info[0]))
        end
      end
      bodies
    end

    private def local_handler_params(branch_body : String, function_bodies : Hash(String, String)) : Array(Param)
      params = [] of Param
      pending = local_handler_calls(branch_body)
      visited = Set(String).new
      index = 0
      while index < pending.size
        name = pending[index]
        index += 1
        next unless visited.add?(name)
        body = function_bodies[name]?
        next unless body
        params.concat(Helper.request_params(body))
        pending.concat(local_handler_calls(body))
      end
      params
    end

    private def local_handler_calls(body : String) : Array(String)
      Noir::DartCalleeExtractor.callees_for_body(body, "", 1).compact_map do |entry|
        name = entry[0]
        next if name.includes?('.') || name.empty?
        name if name[0] == '_' || name[0].lowercase?
      end.uniq!
    end

    private def unique_params(params : Array(Param)) : Array(Param)
      seen = Set({String, String}).new
      params.select { |param| seen.add?({param.name, param.param_type}) }
    end

    # Walk `case HttpMethod.X:` clauses in order, coalescing empty
    # fall-through cases into the group that shares their handler body.
    # Any group whose body resolves to a `methodNotAllowed`/405 response
    # contributes its verbs to the rejected set.
    private def rejected_verbs(cleaned : String) : Set(String)
      rejected = Set(String).new
      clauses = [] of {verb: String, match_begin: Int32, body_start: Int32}
      cleaned.scan(CASE_METHOD_REGEX) do |m|
        verb = HTTP_METHOD_MAP[m[1]]?
        next unless verb
        match_begin = m.begin(0)
        body_start = m.end(0)
        next unless match_begin && body_start
        clauses << {verb: verb, match_begin: match_begin, body_start: body_start}
      end

      pending = [] of String
      clauses.each_with_index do |clause, idx|
        pending << clause[:verb]
        # Bound at the *next clause's* `case` keyword (not its body) so an
        # empty fall-through case isn't credited with the following
        # `case ...:` text and mistaken for a real handler body.
        limit = idx + 1 < clauses.size ? clauses[idx + 1][:match_begin] : cleaned.size
        body = clause_body(cleaned, clause[:body_start], limit)
        next if body.strip.empty? # empty case falls through to the next

        if body.matches?(METHOD_NOT_ALLOWED_REGEX)
          pending.each { |v| rejected << v }
        end
        pending.clear
      end

      rejected
    end

    # The handler body for a `case` clause runs until the next clause or
    # the closing brace of the switch — whichever comes first. We bound
    # at the earliest of a `}`, a `case`, or a `default` keyword so the
    # last enumerated method-case can't sweep in a trailing `default:`
    # arm (whose `405`/`methodNotAllowed` would wrongly tar the case).
    CLAUSE_BOUNDARY_REGEX = /\}|\bcase\b|\bdefault\b/

    private def clause_body(cleaned : String, start : Int32, limit : Int32) : String
      slice = cleaned[start...limit]
      if m = slice.match(CLAUSE_BOUNDARY_REGEX)
        cut = m.begin(0)
        return slice[0...cut] if cut
      end
      slice
    end
  end
end
