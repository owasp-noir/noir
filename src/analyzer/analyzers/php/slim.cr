require "../../engines/php_engine"

module Analyzer::Php
  class Slim < PhpEngine
    analyzer_for "php_slim"

    # ASCII byte values scanned by `find_matching_close_brace` below. Both
    # are < 0x80, so they can never collide with a UTF-8 multi-byte
    # continuation/lead byte (>= 0x80) — same invariant
    # `PhpEngine#find_matching_php_close_brace` relies on.
    private BYTE_LBRACE    = '{'.ord.to_u8
    private BYTE_RBRACE    = '}'.ord.to_u8
    private BYTE_DQUOTE    = '"'.ord.to_u8
    private BYTE_SQUOTE    = '\''.ord.to_u8
    private BYTE_BACKSLASH = '\\'.ord.to_u8

    # `RouteCollectorProxy::any` maps exactly these verbs.
    ANY_VERBS = %w[GET POST PUT PATCH DELETE OPTIONS]

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      return endpoints unless path.ends_with?(".php")
      include_callee = callees_needed?

      content = read_file_content(path)
      if slim_relevant?(content)
        endpoints = analyze_routes_content(php_code(content), "", path, include_callee)
      end

      endpoints
    end

    # Precompiled once at load: these four markers used to be four separate
    # `String#includes?` scans of the whole file ORed together. Crystal's
    # `String#includes?` is measurably slower than a single precompiled
    # `Regex#matches?` call, and this runs on every .php file fed into the
    # analyzer during a project-wide scan.
    RELEVANCE_MARKER_RE = /Slim\\|SlimFramework|AppFactory|RouteCollectorProxy/

    # Cheap pre-filter: avoid heavy regex work on files that clearly aren't
    # Slim. Any file that reaches this analyzer via detection is usually in
    # a Slim project, but project-wide scans still feed unrelated PHP here.
    # Route-collector handles that belong to a different PHP framework by
    # convention: `$routes` is CodeIgniter 4 and CakePHP, `$builder` is
    # CakePHP's `RouteBuilder`, `$router` is Lumen. Slim's own docs and
    # skeleton use `$app` and `$group` throughout.
    #
    # This only gates the marker-less fallback below. Every PHP analyzer is fed
    # every `.php` file in the scan, so in a repo holding more than one PHP
    # framework that fallback read `$routes->get('users/(:num)', …)` out of
    # CodeIgniter's `app/Config/Routes.php` and `$builder->get('/status', …)`
    # out of CakePHP's `config/routes.php`, and emitted both as Slim routes. A
    # genuine Slim file naming `Slim\` keeps working regardless of what it
    # calls its variables.
    FOREIGN_ROUTE_COLLECTORS = Set{"routes", "router", "route", "builder"}

    VERB_CALL_RECEIVER_RE = /\$(\w+)->(?:get|post|put|patch|delete|options|head|any|map|group)\s*\(/i

    # Mezzio registers its programmatic routes on `$app->get('/x', Handler::class)`
    # — the same expression Slim uses — so Slim read Mezzio's route table as
    # its own. `Mezzio\` is the one unambiguous marker: a Mezzio application
    # names it, and Slim never does.
    #
    # `Laminas\` deliberately isn't on this list. Slim apps pull in
    # `Laminas\Diactoros` for PSR-7 all the time, so excluding on it would
    # drop their routes.
    MEZZIO_MARKER_RE = /Mezzio\\/

    private def slim_relevant?(content : String) : Bool
      return false if content.matches?(MEZZIO_MARKER_RE) && !content.matches?(RELEVANCE_MARKER_RE)
      return true if content.matches?(RELEVANCE_MARKER_RE)
      # Verb/map/group registrations are always `$var->method(`. Skip the
      # heavier verb regex when no `->` call shape is present.
      return false unless content.includes?("->")
      # Relevant as soon as one registration is made on a handle that isn't
      # another framework's — a file where every one of them is foreign is
      # that framework's route file, not a marker-less Slim one.
      content.scan(VERB_CALL_RECEIVER_RE) do |match|
        return true unless FOREIGN_ROUTE_COLLECTORS.includes?(match[1].downcase)
      end
      false
    end

    private def analyze_routes_content(content : String,
                                       prefix : String,
                                       file_path : String,
                                       include_callee : Bool,
                                       base_line : Int32 = 1,
                                       depth : Int32 = 0,
                                       php_mode : Bool = false) : Array(Endpoint)
      endpoints = [] of Endpoint

      working_content = content

      # 1. Recursively extract group blocks: $app->group("/prefix", function(...) { ... })
      #    Removing each group body from working_content prevents the verb pass
      #    below from double-counting its nested routes.
      loop do
        info = find_group_call(working_content, php_mode)
        break unless info

        match_start, after_open_brace, body_end, close_end, group_prefix = info
        group_body = working_content[after_open_brace...body_end]
        if depth < ROUTE_GROUP_MAX_DEPTH
          group_base_line = base_line + newline_count_before(working_content, after_open_brace)
          new_prefix = build_full_path(prefix, group_prefix)
          endpoints.concat(analyze_routes_content(group_body, new_prefix, file_path, include_callee, group_base_line, depth + 1, true))
        else
          record_route_group_depth_skip(file_path)
        end

        replacement = "\n" * working_content[match_start...close_end].count('\n')
        working_content = working_content[0...match_start] + replacement + working_content[close_end..]
      end

      # 2. HTTP verb routes: $app->get("/path", handler), $group->post("/items", handler).
      #    Advance `pos` past each matched handler body so nested calls
      #    (e.g. an HTTP client call inside the closure) can't impersonate
      #    a route at the outer level.
      # Keep the path literal on a single line (no quotes, no newlines) so an
      # unrelated `$obj->get('key')` can't pull in following code as a route.
      # The path may be empty: `$group->get('', …)` routes the group prefix
      # itself (slim-skeleton's `/users`).
      #
      # The pattern must also be empty, start with `/`, be an optional
      # segment `[…]` or start with an interpolated prefix followed by a `/`
      # (`"{$apiPrefix}/users"`, `"$base/login"`): Slim joins it onto the
      # group prefix as a string and FastRoute only sees URIs that start with
      # `/`. Without that, a config getter (`$conf->get('general.timezone',
      # 'UTC')`), an HTTP client or a collection `put("$key", …)` reads as a
      # route.
      verb_regex = /(\$\w+)->(get|post|put|patch|delete|options|head|any)\s*\(\s*['"]((?:(?:[\/\[]|(?:\{\$\w+\}|\$\w+)\/)[^'"\r\n]*)?)['"]\s*,/i
      offsets = Noir::CharOffsets.new(working_content)
      lexer = Noir::PhpLexer.new(working_content, php_mode: php_mode)
      pos = 0
      while m = offsets.match(verb_regex, pos)
        unless lexer.in_code?(offsets.begin(m))
          pos = offsets.end(m)
          next
        end
        after_args = offsets.end(m)
        details = Details.new(PathInfo.new(file_path, base_line + offsets.line(offsets.begin(m)) - 1))

        verb = m[2].upcase
        methods = verb == "ANY" ? ANY_VERBS : [verb]
        route_path = m[3]

        handler_body, next_pos, body_start_line = extract_handler_body_with_end(offsets, after_args, base_line)
        handler_params = handler_body ? extract_handler_params(handler_body) : [] of Param

        expand_slim_paths(prefix, route_path).each do |full_path|
          params = extract_brace_path_params(full_path)
          params.concat(handler_params)
          params = dedup_params(params)

          methods.each do |method|
            endpoint = Endpoint.new(full_path, method, params.dup, details.dup)
            attach_handler_callees(endpoint, handler_body, file_path, body_start_line) if include_callee
            endpoints << endpoint
          end
        end
        pos = next_pos
      end

      # 3. Multi-method map routes: $app->map(["GET","POST"], "/path", handler)
      map_regex = /(\$\w+)->map\s*\(\s*\[([^\]]+)\]\s*,\s*['"]((?:(?:[\/\[]|(?:\{\$\w+\}|\$\w+)\/)[^'"\r\n]*)?)['"]\s*,/i
      pos = 0
      while m = offsets.match(map_regex, pos)
        unless lexer.in_code?(offsets.begin(m))
          pos = offsets.end(m)
          next
        end
        after_args = offsets.end(m)
        details = Details.new(PathInfo.new(file_path, base_line + offsets.line(offsets.begin(m)) - 1))

        methods = m[2].scan(/['"]([^'"]+)['"]/).map(&.[1].upcase)

        handler_body, next_pos, body_start_line = extract_handler_body_with_end(offsets, after_args, base_line)
        pos = next_pos

        next if methods.empty?

        route_path = m[3]
        handler_params = handler_body ? extract_handler_params(handler_body) : [] of Param

        expand_slim_paths(prefix, route_path).each do |full_path|
          params = extract_brace_path_params(full_path)
          params.concat(handler_params)
          params = dedup_params(params)

          methods.each do |http_method|
            endpoint = Endpoint.new(full_path, http_method, params.dup, details.dup)
            attach_handler_callees(endpoint, handler_body, file_path, body_start_line) if include_callee
            endpoints << endpoint
          end
        end
      end

      endpoints
    end

    MAX_OPTIONAL_VARIANTS = 16

    # Expand FastRoute optional `[...]` segments on both group prefix and
    # route path before joining so `[/{id:\d+}]` under `/books` produces
    # `/books` and `/books/{id:\d+}` without introducing `/[/`.
    private def expand_slim_paths(prefix : String, route_path : String) : Array(String)
      prefixes = expand_fastroute_optionals(prefix)
      paths = expand_fastroute_optionals(route_path)
      expanded = [] of String
      prefixes.each do |pref|
        paths.each do |part|
          joined = build_full_path(pref, part)
          joined = "/" if joined.empty?
          expanded << joined unless expanded.includes?(joined)
        end
      end
      expanded
    end

    # FastRoute's `[...]` optional groups live outside `{...}` regex
    # constraints (`[0-9]` inside `{year:[0-9]{4}}` is a character class).
    private def expand_fastroute_optionals(path : String, budget : Int32 = MAX_OPTIONAL_VARIANTS) : Array(String)
      return [path] unless path.includes?('[') && budget > 1

      span = first_optional_bracket_span(path)
      return [path] unless span

      open_idx, close_idx = span
      before = path[0...open_idx]
      inner = path[open_idx + 1...close_idx]
      after = path[close_idx + 1..]

      without = expand_fastroute_optionals(before + after, budget // 2)
      included = expand_fastroute_optionals(before + inner + after, budget - without.size)
      (without + included).uniq!
    end

    private def first_optional_bracket_span(path : String) : {Int32, Int32}?
      brace_depth = 0
      bracket_depth = 0
      open_idx = -1
      escaped = false

      path.each_char_with_index do |ch, i|
        if escaped
          escaped = false
          next
        end
        if ch == '\\'
          escaped = true
          next
        end

        if ch == '{'
          brace_depth += 1
        elsif ch == '}' && brace_depth > 0
          brace_depth -= 1
        elsif brace_depth == 0
          if ch == '['
            open_idx = i if bracket_depth == 0
            bracket_depth += 1
          elsif ch == ']' && bracket_depth > 0
            bracket_depth -= 1
            return {open_idx, i} if bracket_depth == 0 && open_idx >= 0
          end
        end
      end

      nil
    end

    # Locate the first `$var->group("/prefix", function(...) { ... })` call
    # in the given content and return its span + extracted prefix.
    private def find_group_call(content : String, php_mode : Bool) : Tuple(Int32, Int32, Int32, Int32, String)?
      regex = /(\$\w+)->group\s*\(\s*['"]([^'"]*)['"]\s*,\s*(?:static\s+)?function\s*\([^)]*\)\s*(?:use\s*\([^)]*\)\s*)?(?::\s*[^{=]+)?\{/i
      offsets = Noir::CharOffsets.new(content)
      lexer = Noir::PhpLexer.new(content, php_mode: php_mode)
      pos = 0
      m = nil.as(Regex::MatchData?)
      match_start = 0
      while found = offsets.match(regex, pos)
        match_start = offsets.begin(found)
        if lexer.in_code?(match_start)
          m = found
          break
        end
        pos = offsets.end(found)
      end
      return unless m

      brace_pos = offsets.end(m) - 1
      close_byte = find_matching_close_brace(content, m.byte_end(0) - 1)
      return unless close_byte
      body_end = offsets.char(close_byte)

      # Consume the closing `)` (and optional `;`) that terminates the group call.
      close_end = body_end + 1
      while close_end < content.size && content[close_end].ascii_whitespace?
        close_end += 1
      end
      if close_end < content.size && content[close_end] == ')'
        close_end += 1
        if close_end < content.size && content[close_end] == ';'
          close_end += 1
        end
      end

      {match_start, brace_pos + 1, body_end, close_end, m[2]}
    end

    # Scan forward from `pos` to find the immediate handler closure body,
    # if the handler is an inline `function(...) { ... }`. Returns the body
    # text (or nil when the handler is a string/callable or brace matching
    # fails) together with the position after the handler so the caller can
    # resume scanning past it.
    private def extract_handler_body_with_end(offsets : Noir::CharOffsets, pos : Int32, base_line : Int32) : Tuple(String?, Int32, Int32?)
      size = offsets.content.size
      return {nil, pos, nil} unless pos < size

      scan_pos = pos
      while offsets.ascii_whitespace?(scan_pos)
        scan_pos += 1
      end
      return {nil, pos, nil} unless scan_pos < size

      m = offsets.match(INLINE_CLOSURE_HEAD_RE, scan_pos)
      return {nil, pos, nil} unless m

      close_byte = find_matching_close_brace(offsets.content, m.byte_end(0) - 1)
      return {nil, pos, nil} unless close_byte

      brace_pos = offsets.end(m) - 1
      body_end = offsets.char(close_byte)
      body_start_line = base_line + offsets.line(brace_pos) - 1
      {offsets.slice(brace_pos + 1, body_end), body_end + 1, body_start_line}
    end

    # Byte-level scan for O(1) positional access instead of the previous
    # `String#[](Int)` per-character loop, which is O(n) on any string
    # containing a multi-byte UTF-8 character and turned a single call into
    # O(n^2) — see `PhpEngine#find_matching_php_close_brace` for the same
    # fix applied to the shared brace matcher. `find_group_call` and
    # `extract_handler_body_with_end` both call this over the full
    # remainder of the file, so this is the hot path for any Slim routes
    # file with non-ASCII content (e.g. CJK comments/strings). Takes and
    # returns BYTE offsets.
    private def find_matching_close_brace(content : String, start : Int32) : Int32?
      bytes = content.to_slice
      return unless start < bytes.size && bytes[start] == BYTE_LBRACE

      depth = 0
      in_string = false
      quote_byte = 0_u8
      pos = start
      size = bytes.size
      while pos < size
        byte = bytes[pos]
        if !in_string
          case byte
          when BYTE_LBRACE
            depth += 1
          when BYTE_RBRACE
            depth -= 1
            return pos if depth == 0
          when BYTE_DQUOTE, BYTE_SQUOTE
            in_string = true
            quote_byte = byte
          end
        elsif byte == BYTE_BACKSLASH
          pos += 1
        elsif byte == quote_byte
          in_string = false
        end
        pos += 1
      end

      nil
    end

    PARAM_PATTERNS = [
      {/\$args\s*\[\s*['"]([^'"]+)['"]\s*\]/, "path"},
      {/->getQueryParams\s*\(\s*\)\s*\[\s*['"]([^'"]+)['"]\s*\]/, "query"},
      {/->getParsedBody\s*\(\s*\)\s*\[\s*['"]([^'"]+)['"]\s*\]/, "form"},
      {/->getHeaderLine\s*\(\s*['"]([^'"]+)['"]\s*\)/, "header"},
      {/->getHeader\s*\(\s*['"]([^'"]+)['"]\s*\)/, "header"},
      {/->getCookieParams\s*\(\s*\)\s*\[\s*['"]([^'"]+)['"]\s*\]/, "cookie"},
    ]

    # Extract request-parameter references from a handler body. Skips
    # duplicates within the same handler so the endpoint param list reflects
    # distinct inputs instead of repeated reads.
    private def extract_handler_params(body : String) : Array(Param)
      params = [] of Param
      return params unless body.includes?("$args") || body.includes?("->get")

      # Handler bodies are PHP fragments without an opening tag.
      lexer = Noir::PhpLexer.new(body, php_mode: true)
      seen = Set(String).new

      PARAM_PATTERNS.each do |entry|
        pattern, type = entry
        body.scan(pattern) do |m|
          next unless lexer.in_code?(m.begin(0))
          name = m[1]
          key = "#{type}:#{name}"
          next if seen.includes?(key)
          params << Param.new(name, "", type)
          seen.add(key)
        end
      end

      params
    end
  end
end
