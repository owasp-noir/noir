require "../../engines/erlang_engine"
require "../../../utils/top_level_split"
require "set"

module Analyzer::Erlang
  # Elli has no router at all — an `elli_handler` callback module routes
  # by pattern-matching the method and the split path in its `handle/3`
  # function head:
  #
  #     handle(Req, _Args) ->
  #         handle(Req#req.method, elli_request:path(Req), Req).
  #
  #     handle('GET', [<<"hello">>, <<"world">>], _Req) ->
  #         {ok, [], <<"Hello World!">>};
  #     handle('POST', [<<"users">>], Req) ->
  #         ...
  #
  # Unlike Cowboy the verb is right there in the clause head, so no
  # cross-module lookup is needed.
  class Elli < ErlangEngine
    analyzer_for "erlang_elli"

    # The 2-arity `handle(Req, _Args)` dispatcher carries no path, so the
    # head must bind a list in slot 2 to count as a route.
    CLAUSE_HEAD_REGEX = /\A\s*([a-z][A-Za-z0-9_@]*)\s*\(\s*(?:'([A-Za-z]+)'|<<\s*"([A-Za-z]+)"\s*>>|~[bB]?"([A-Za-z]+)"|([A-Z_][A-Za-z0-9_]*))\s*,\s*\[/
    HANDLE_CALL_START = /\bhandle\s*\(/
    ROUTE_CALL_START  = /\A\s*([a-z][A-Za-z0-9_@]*)\s*\(/
    ELLI_MARKER_REGEX = /\b(?:elli_handler\b|elli_request\s*:)/
    NEXT_FUNC_HEAD    = /\A[a-z][A-Za-z0-9_@]*\s*\(/
    NEXT_HANDLE_LINE  = /\A\s*handle\s*\(/
    MAX_HEAD_LINES    = 10

    BINARY_SEGMENT            = /\A(?:<<\s*"((?:[^"\\]|\\.)*)"\s*>>|~[bB]?"((?:[^"\\]|\\.)*)")\z/
    BINARY_PREFIX_VAR_SEGMENT = /\A<<\s*"((?:[^"\\]|\\.)*)"\s*,\s*([A-Z][A-Za-z0-9_]*|_[A-Za-z0-9_]+)\s*(?::[^\/,>]+)?\/(?:binary|bytes)\s*>>\z/
    BINARY_VAR_SEGMENT        = /\A<<\s*([A-Z][A-Za-z0-9_]*|_[A-Za-z0-9_]+)\s*(?::[^\/,>]+)?\/(?:binary|bytes)\s*>>\z/
    VARIABLE                  = /\A[A-Z][A-Za-z0-9_]*\z/

    PATH_SPLIT_RULES = Noir::TopLevelSplit::Rules.new(
      nest: Noir::TopLevelSplit::Nest::Paren | Noir::TopLevelSplit::Nest::Bracket |
            Noir::TopLevelSplit::Nest::Brace | Noir::TopLevelSplit::Nest::Angle,
      quotes: "\"",
    )

    HTTP_VERBS = Set{"GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "TRACE", "CONNECT"}

    GET_ARG_REGEX       = /elli_request:get_arg(?:_decoded)?\s*\(\s*(?:<<\s*"([^"]+)"\s*>>|~[bB]?"([^"]+)")/
    POST_ARG_REGEX      = /elli_request:post_arg(?:_decoded)?\s*\(\s*(?:<<\s*"([^"]+)"\s*>>|~[bB]?"([^"]+)")/
    HEADER_REGEX        = /elli_request:get_header\s*\(\s*(?:<<\s*"([^"]+)"\s*>>|~[bB]?"([^"]+)")/
    RANGE_REGEX         = /elli_request:get_range\s*\(/
    BODY_REGEX          = /elli_request:(?:body|post_args(?:_decoded)?)\s*\(/
    GET_ARGS_LIST_MATCH = /\[([^\]]+)\]\s*=\s*elli_request:get_args(?:_decoded)?\s*\(/
    POST_ARGS_LIST_RE   = /\[([^\]]+)\]\s*=\s*elli_request:post_args(?:_decoded)?\s*\(/
    TUPLE_KEY_REGEX     = /\{\s*(?:<<\s*"([^"]+)"\s*>>|~[bB]?"([^"]+)")\s*,/
    GET_ARGS_ASSIGN     = /([A-Z_][A-Za-z0-9_]*)\s*=\s*elli_request:get_args(?:_decoded)?\s*\(/
    POST_ARGS_ASSIGN    = /([A-Z_][A-Za-z0-9_]*)\s*=\s*elli_request:post_args(?:_decoded)?\s*\(/
    PROPLIST_LOOKUP_RE  = /(?:proplists:get_value\s*\(\s*(?:<<\s*"([^"]+)"\s*>>|~[bB]?"([^"]+)")\s*,\s*([A-Z_][A-Za-z0-9_]*)|lists:keyfind\s*\(\s*(?:<<\s*"([^"]+)"\s*>>|~[bB]?"([^"]+)")\s*,\s*1\s*,\s*([A-Z_][A-Za-z0-9_]*))/

    protected def scan_target_files : Array(String)
      get_files_by_extension(".erl")
    end

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      content = read_file_content(path)
      # Every Elli handler implements `handle/2` and references `elli`.
      return endpoints unless content.includes?("elli")
      return endpoints unless content.matches?(/\bhandle\s*\(/)

      cleaned = Helper.mask_ifdef_test(Helper.strip_erlang_comments(content))
      return endpoints unless cleaned.matches?(ELLI_MARKER_REGEX)

      process_file(path, cleaned, endpoints)
      endpoints
    end

    private def process_file(path : String, content : String, endpoints : Array(Endpoint))
      route_fn = delegated_route_function(content) || "handle"
      lines = content.lines

      lines.each_with_index do |line, idx|
        m = line.match(CLAUSE_HEAD_REGEX)
        next unless m

        fn_name = m[1]
        next unless fn_name == "handle" || fn_name == route_fn

        verb = m[2]? || m[3]? || m[4]? || m[5]?
        next unless verb

        # `handle(Method, Path, Req)` — the dispatcher clause, or a
        # catch-all. Neither is a concrete route.
        method = verb.upcase
        next unless HTTP_VERBS.includes?(method)

        pattern_body, head_end_idx = extract_path_list(lines, idx, m.end(0) - 1)
        next unless pattern_body

        url, params = parse_pattern(pattern_body)
        body = clause_body(lines, idx, head_end_idx, route_fn)
        params.concat(extract_params(body, params))

        details = Details.new(PathInfo.new(path, idx + 1))
        endpoints << Endpoint.new(url, method, params, details)
      end
    end

    # Resolve the helper called by a handle dispatcher. Erlang calls can nest
    # inside the argument list (`route(elli_request:method(Req), ...)`), so a
    # `[^)]*` regex stops at the first inner call and misses the route clauses.
    private def delegated_route_function(content : String) : String?
      offset = 0
      while match = HANDLE_CALL_START.match(content, offset)
        open_idx = match.byte_end(0) - 1
        close_idx = balanced_call_end(content, open_idx)
        unless close_idx
          offset = match.byte_end(0)
          next
        end

        arrow_idx = content.index("->", close_idx + 1)
        unless arrow_idx
          offset = close_idx + 1
          next
        end

        between = content.byte_slice(close_idx + 1, arrow_idx - close_idx - 1)
        unless between.strip.empty? || between.lstrip.starts_with?("when ")
          offset = close_idx + 1
          next
        end

        body_start = arrow_idx + 2
        body = content.byte_slice(body_start, content.bytesize - body_start)
        if call = ROUTE_CALL_START.match(body)
          target_open = body_start + call.byte_end(0) - 1
          if target_close = balanced_call_end(content, target_open)
            target = content.byte_slice(target_open, target_close - target_open + 1)
            if target.includes?("#req.method") || target.includes?("elli_request:method")
              return call[1]
            end
          end
        end

        offset = close_idx + 1
      end
      nil
    end

    # Return the byte offset of a call's closing parenthesis, ignoring nested
    # calls and delimiters inside Erlang strings, quoted atoms, or `$` chars.
    private def balanced_call_end(text : String, open_idx : Int32) : Int32?
      bytes = text.to_slice
      return unless open_idx >= 0 && open_idx < bytes.size && bytes[open_idx] == '('.ord

      depth = 0
      i = open_idx
      while i < bytes.size
        byte = bytes[i]
        if byte == '$'.ord && i + 1 < bytes.size
          next_byte = bytes[i + 1]
          i += 2
          i += 1 if next_byte == '\\'.ord && i < bytes.size
          next
        end

        if byte == '"'.ord || byte == '\''.ord
          quote = byte
          i += 1
          while i < bytes.size
            current = bytes[i]
            if current == '\\'.ord && i + 1 < bytes.size
              i += 2
              next
            end
            i += 1
            break if current == quote
          end
          next
        end

        if byte == '('.ord
          depth += 1
        elsif byte == ')'.ord
          depth -= 1
          return i if depth == 0
        end
        i += 1
      end
      nil
    end

    # Reads the `[...]` path list starting at `open_col` on `lines[start_idx]`,
    # spanning up to `MAX_HEAD_LINES` lines if the pattern wraps.
    private def extract_path_list(lines : Array(String), start_idx : Int32, open_col : Int32) : Tuple(String?, Int32)
      depth = 0
      in_quote = false
      buf = String::Builder.new
      end_limit = Math.min(start_idx + MAX_HEAD_LINES, lines.size - 1)

      (start_idx..end_limit).each do |li|
        line = lines[li]
        start_c = li == start_idx ? open_col : 0
        i = start_c
        while i < line.size
          ch = line[i]
          if in_quote
            if ch == '\\' && i + 1 < line.size
              buf << ch << line[i + 1]
              i += 2
              next
            end
            in_quote = false if ch == '"'
            buf << ch if depth > 0
            i += 1
            next
          end

          if ch == '"'
            in_quote = true
            buf << ch if depth > 0
          elsif ch == '['
            buf << ch if depth > 0
            depth += 1
          elsif ch == ']'
            depth -= 1
            return {buf.to_s, li} if depth == 0
            buf << ch
          else
            buf << ch if depth > 0
          end
          i += 1
        end
        buf << ' ' if depth > 0
      end

      {nil, start_idx}
    end

    # Elli path patterns are lists of binary segments, optionally with a
    # `|Rest` tail: `[<<"users">>, Id]`, `[<<"static">>|_]`.
    private def parse_pattern(body : String) : Tuple(String, Array(Param))
      params = [] of Param
      seen = Set(String).new
      rendered = [] of String

      parts = Noir::TopLevelSplit.split(body, '|', PATH_SPLIT_RULES)
      head = parts.first? || ""
      has_tail = parts.size > 1

      Noir::TopLevelSplit.split(head, ',', PATH_SPLIT_RULES).each do |segment|
        next if segment.empty?

        if m = segment.match(BINARY_SEGMENT)
          literal = m[1]? || m[2]?
          rendered << literal if literal && !literal.empty?
          next
        end

        if m = segment.match(BINARY_VAR_SEGMENT)
          name = m[1].lstrip('_').underscore
          if name.empty?
            rendered << "*"
          else
            rendered << ":#{name}"
            params << Param.new(name, "", "path") if seen.add?(name)
          end
          next
        end

        if m = segment.match(BINARY_PREFIX_VAR_SEGMENT)
          name = m[2].lstrip('_').underscore
          if name.empty?
            rendered << m[1]
          else
            rendered << "#{m[1]}:#{name}"
            params << Param.new(name, "", "path") if seen.add?(name)
          end
          next
        end

        if segment == "_"
          rendered << "*"
          next
        end

        if segment.starts_with?('_')
          # `_Name` is a named Erlang variable that intentionally suppresses
          # unused-variable warnings, not the anonymous wildcard `_`.
          name = segment.lstrip('_').underscore
          unless name.empty?
            rendered << ":#{name}"
            params << Param.new(name, "", "path") if seen.add?(name)
            next
          end
          rendered << "*"
          next
        end

        if segment.matches?(VARIABLE)
          # `Id` binds the segment; noir's convention is a lowercase
          # param name.
          name = segment.underscore
          rendered << ":#{name}"
          params << Param.new(name, "", "path") if seen.add?(name)
          next
        end

        # `Var = <<"literal">>` or `<<"literal">> = Var`
        if segment.includes?('=')
          left, _, right = segment.partition('=')
          if (lm = left.strip.match(BINARY_SEGMENT)) || (rm = right.strip.match(BINARY_SEGMENT))
            literal = (lm && (lm[1]? || lm[2]?)) || (rm && (rm[1]? || rm[2]?))
            rendered << literal if literal && !literal.empty?
            next
          end
        end

        rendered << segment
      end

      # A `|Rest` tail matches every remaining segment; `|_` discards
      # them, but either way the route covers deeper paths.
      rendered << "*" if has_tail

      url = rendered.empty? ? "/" : "/#{rendered.join("/")}"
      {url, params}
    end

    private def clause_body(lines : Array(String), start_idx : Int32, head_end_idx : Int32, route_fn : String) : String
      String.build do |io|
        (start_idx..head_end_idx).each do |li|
          io << lines[li] << '\n'
        end

        # Single-line clause ending with `.` or `;`
        last_head = lines[head_end_idx].rstrip
        return io.to_s if last_head.ends_with?('.') || last_head.ends_with?(';')

        i = head_end_idx + 1
        while i < lines.size
          line = lines[i]
          break if line.matches?(NEXT_HANDLE_LINE)
          if m = line.match(NEXT_FUNC_HEAD)
            break if m[0] != "" # New top-level function or next clause
          end
          break if route_fn != "handle" && line.lstrip.starts_with?("#{route_fn}(")
          io << line << '\n'
          # A top-level `.` terminates the function in Erlang, preventing the
          # last route clause from bleeding into subsequent helper functions.
          break if line.rstrip.ends_with?('.')
          i += 1
        end
      end
    end

    private def extract_params(body : String, existing : Array(Param)) : Array(Param)
      return [] of Param unless body.includes?("elli_request:")

      params = [] of Param
      seen = Set(Tuple(String, String)).new
      existing.each { |param| seen.add({param.name, param.param_type}) }

      body.scan(GET_ARG_REGEX) do |m|
        name = m[1]? || m[2]?
        params << Param.new(name, "", "query") if name && seen.add?({name, "query"})
      end

      body.scan(GET_ARGS_LIST_MATCH) do |m|
        m[1].scan(TUPLE_KEY_REGEX) do |k|
          name = k[1]? || k[2]?
          params << Param.new(name, "", "query") if name && seen.add?({name, "query"})
        end
      end

      body.scan(POST_ARG_REGEX) do |m|
        name = m[1]? || m[2]?
        params << Param.new(name, "", "body") if name && seen.add?({name, "body"})
      end

      body.scan(POST_ARGS_LIST_RE) do |m|
        m[1].scan(TUPLE_KEY_REGEX) do |k|
          name = k[1]? || k[2]?
          params << Param.new(name, "", "body") if name && seen.add?({name, "body"})
        end
      end

      get_vars = Set(String).new
      body.scan(GET_ARGS_ASSIGN) { |m| get_vars.add(m[1]) }
      post_vars = Set(String).new
      body.scan(POST_ARGS_ASSIGN) { |m| post_vars.add(m[1]) }

      if !get_vars.empty? || !post_vars.empty?
        body.scan(PROPLIST_LOOKUP_RE) do |m|
          key = m[1]? || m[2]? || m[4]? || m[5]?
          var = m[3]? || m[6]?
          next unless key && var
          if get_vars.includes?(var)
            params << Param.new(key, "", "query") if seen.add?({key, "query"})
          elsif post_vars.includes?(var)
            params << Param.new(key, "", "body") if seen.add?({key, "body"})
          end
        end
      end

      body.scan(HEADER_REGEX) do |m|
        name = m[1]? || m[2]?
        params << Param.new(name, "", "header") if name && seen.add?({name, "header"})
      end

      if body.matches?(RANGE_REGEX) && seen.add?({"Range", "header"})
        params << Param.new("Range", "", "header")
      end

      if body.matches?(BODY_REGEX) && seen.add?({"body", "body"})
        params << Param.new("body", "", "body")
      end

      params
    end
  end
end
