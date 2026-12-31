require "../../engines/crystal_engine"

module Analyzer::Crystal
  class Http < CrystalEngine
    analyzer_for "crystal_http"

    # Precompiled regexes (avoid repeated compilation of interpolated literals inside
    # the per-line hot path; mirrors the VERB_ROUTE_PATTERNS approach in grip.cr).
    METHOD_THEN_PATH_RE = /(?<![\w.@:])context\.request\.method\s*(?:==|===)\s*["'](GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS|TRACE|CONNECT|QUERY)["']\s*&&\s*.*(?<![\w.@:])context\.request\.path\s*(?:==|===)\s*["']([^"']+?)["']/
    PATH_THEN_METHOD_RE = /(?<![\w.@:])context\.request\.path\s*(?:==|===)\s*["']([^"']+?)["']\s*&&\s*.*(?<![\w.@:])context\.request\.method\s*(?:==|===)\s*["'](GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS|TRACE|CONNECT|QUERY)["']/
    # An exact compare only: `path.starts_with?("/api/")` guards a subtree
    # and `includes?` a substring, neither of which is a route.
    PATH_COMPARE_RE = /(?<![\w.@:])context\.request\.path\s*(?:==|===)\s*["']([^"']+?)["']/
    WHEN_RE         = /(?:^|[^.\w])when\s+((?:"[^"]*"|'[^']*')(?:\s*,\s*(?:"[^"]*"|'[^']*'))*)(?=\s*(?:,|;|then\b|$))/
    WHEN_LITERAL_RE = /"([^"]*)"|'([^']*)'/
    PATH_CASE_RE    = /(?:^\s*|[=(]\s*|\breturn\s+)(case)\b.*\brequest\.path\b/
    REQUEST_PATH_RE = /\brequest\.path\b/
    PATH_BRANCH_RE  = /^\s*(?:when|else|elsif)\b/
    # The handler's argument goes by any name (`HTTP::Server.new do |ctx|`,
    # `def call(ctx)`, or `ctx = context` inside one). The patterns above
    # read it as `context`, so those names are rewritten to it first. Only a
    # handler's own argument: `ctx.request.path == "/x"` in a Kemal helper
    # taking the context is a guard, not a route.
    HANDLER_ARG_RE   = /HTTP::Server\.new\b[^|]*\|\s*(\w+)|\bdef\s+call\s*\(\s*(\w+)/
    HANDLER_ALIAS_RE = /^\s*(\w+)\s*=\s*(\w+)\s*$/

    record HandlerScope, finish : Int32, depth : Int32, params : Array(Param), routes : Array(Int32)

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint

      source = Noir::CrystalSourceIndex.new(read_file_content(path))
      lines = source.lines

      last_endpoints = [] of Endpoint
      active_route_finish = -1
      active_route_depth = -1
      block_ends = [] of Int32
      handler_scopes = [] of HandlerScope
      all_handler_scopes = [] of HandlerScope

      path_cases = [] of Tuple(Int32, Int32)
      lines = as_context_receiver(lines)
      lines.each_with_index do |stripped, index|
        while block_ends.last?.try { |finish| finish <= index }
          block_ends.pop
        end
        while handler_scopes.last?.try { |scope| scope.finish <= index }
          handler_scopes.pop
        end
        if source.lines[index].matches?(HANDLER_ARG_RE) && (finish = source.ends[index]?)
          scope = HandlerScope.new(finish, source.depths[index], [] of Param, [] of Int32)
          handler_scopes << scope
          all_handler_scopes << scope
        end
        if finish = source.ends[index]?
          block_ends << finish
        end
        if index >= active_route_finish || (source.depths[index] == active_route_depth && stripped.matches?(PATH_BRANCH_RE))
          last_endpoints.clear
        end
        while (active = path_cases.last?) && active[0] < index
          path_cases.pop
          last_endpoints.clear
        end
        if (case_match = stripped.match(PATH_CASE_RE)) &&
           crystal_code_position?(stripped, case_match.byte_begin(1)) &&
           (request_match = stripped.match(REQUEST_PATH_RE)) && crystal_code_position?(stripped, request_match.byte_begin(0))
          path_cases << {source.ends[index]? || index, source.depths[index]}
        end
        in_path_case = path_cases.last?.try { |path_scope| path_scope[1] == source.depths[index] } || false
        last_endpoints.clear if in_path_case && stripped.matches?(PATH_BRANCH_RE)
        line_endpoints = line_to_endpoints(stripped, in_path_case)
        line_endpoints.select! { |endpoint| valid_crystal_route_path?(endpoint.url) }
        unless line_endpoints.empty?
          details = Details.new(PathInfo.new(path, source.rows[index]))
          line_endpoints.map! do |endpoint|
            endpoint.details = details
            endpoint
          end
          if scope = handler_scopes.last?
            line_endpoints.size.times { |n| scope.routes << endpoints.size + n }
          end
          endpoints.concat(line_endpoints)
          last_endpoints = line_endpoints
          active_route_finish = source.ends[index]? || block_ends.last? || index + 1
          active_route_depth = source.depths[index]
        end

        line_to_params(stripped).each do |param|
          last_endpoints.each { |endpoint| endpoint.push_param(detached_crystal_param(param)) }
          if last_endpoints.empty? && (scope = handler_scopes.last?) && source.depths[index] == scope.depth + 1
            scope.params << param
          end
        end
      end

      all_handler_scopes.each do |scope|
        scope.routes.each do |route_index|
          scope.params.each { |param| endpoints[route_index].push_param(detached_crystal_param(param)) }
        end
      end
      endpoints
    end

    # `lines` with each handler argument's `<name>.request.` read as
    # `context.request.`.
    private def as_context_receiver(lines : Array(String)) : Array(String)
      # A `Kemal::Handler#call(env)` is middleware: its path compares are guards.
      kemal_middleware = lines.any?(&.includes?("Kemal::Handler"))
      names = Set(String).new
      lines.each do |line|
        next if !line.includes?("HTTP::Server") && !line.includes?("call") && (names.empty? || !line.includes?('='))
        stripped = Noir::CrystalCalleeExtractor.strip_comment(line)
        if match = stripped.match(HANDLER_ARG_RE)
          names << (match[1]? || match[2]) unless kemal_middleware && match[1]?.nil?
        elsif (match = stripped.match(HANDLER_ALIAS_RE)) && names.includes?(match[2])
          names << match[1]
        end
      end
      names.delete("context")
      return lines if names.empty?

      receiver = /\b(?<![.@:])(?:#{names.map { |name| Regex.escape(name) }.join('|')})\.request\./
      lines.map { |line| line.includes?(".request.") ? line.gsub(receiver, "context.request.") : line }
    end

    HTTP_REQUEST_ACCESSORS = {
      "context.request.query_params" => "query",
      "context.request.form_params"  => "form",
      "context.request.headers"      => "header",
      "context.request.cookies"      => "cookie",
    }

    def line_to_params(content : String) : Array(Param)
      crystal_request_params(content, HTTP_REQUEST_ACCESSORS)
    end

    def line_to_param(content : String) : Param
      line_to_params(content).first? || Param.new("", "", "")
    end

    # `in_path_case` is only used to gate the unconditional `when` matcher.
    # The explicit `method && path` and `path ==` checks are safe to run unconditionally
    # (they mention the request objects) and are therefore handled the same way inside/outside.
    private def line_to_endpoints(content : String, in_path_case : Bool) : Array(Endpoint)
      # No string literal ⇒ no path to extract. Also skip heavy combined
      # method/path regexes unless the request objects appear.
      has_quote = content.includes?('"') || content.includes?("'")
      return [] of Endpoint unless has_quote

      if content.includes?("request.method") && content.includes?("request.path")
        # method + path combined on same line (supports the common "if method && path" pattern)
        content.scan(METHOD_THEN_PATH_RE) do |match|
          next unless crystal_code_position?(content, match.byte_begin(0))

          return [Endpoint.new(normalize_crystal_interpolation(match[2]), match[1])]
        end
        content.scan(PATH_THEN_METHOD_RE) do |match|
          next unless crystal_code_position?(content, match.byte_begin(0))

          return [Endpoint.new(normalize_crystal_interpolation(match[1]), match[2])]
        end
      end

      # if/elsif explicit path match (common in handlers)
      if content.includes?("request.path")
        content.scan(PATH_COMPARE_RE) do |match|
          next unless crystal_code_position?(content, match.byte_begin(0))

          p = match[1]
          if valid_crystal_route_path?(p)
            return [Endpoint.new(normalize_crystal_interpolation(p), "GET")]
          end
        end
      end

      # `when "/path", "/alias"` — only in a `case ...request.path` block.
      # This avoids matching unrelated `case` / `when` statements that contain path-like strings
      # (e.g. `case status; when "/foo" ...` or documentation strings that leak past heredoc mask).
      if in_path_case && content.includes?("when")
        content.scan(WHEN_RE) do |match|
          next unless crystal_code_position?(content, match.byte_begin(0))

          return match[1].scan(WHEN_LITERAL_RE).compact_map do |literal|
            p = literal[1]? || literal[2]
            Endpoint.new(normalize_crystal_interpolation(p), "GET") if valid_crystal_route_path?(p)
          end
        end
      end

      [] of Endpoint
    end
  end
end
