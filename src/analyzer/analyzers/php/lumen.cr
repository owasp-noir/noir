require "../../engines/php_engine"

module Analyzer::Php
  # Lumen is Laravel's micro-framework. Routes are registered against an
  # injected `$router` (not the Laravel `Route::` facade), and groups carry
  # their prefix in an associative array — `$router->group(['prefix' => 'x'],
  # function () use ($router) { ... })`. That's a distinct enough shape from
  # Laravel's facade-style routing that it gets its own analyzer rather than
  # extending `Laravel`.
  class Lumen < PhpEngine
    analyzer_for "php_lumen"

    private record RouteGroup, prefix : String, body : String, body_start : Int32, body_end : Int32

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      return endpoints unless path.ends_with?(".php")

      include_callee = callees_needed?

      content = read_file_content(path)
      if lumen_relevant?(content)
        endpoints = analyze_routes_content(php_code(content), "", path, include_callee)
      end

      endpoints
    end

    # Cheap pre-filter so a project-wide PHP scan doesn't burn regex time on
    # every unrelated `.php` file feeding into the analyzer.
    private def lumen_relevant?(content : String) : Bool
      return true if content.includes?("Laravel\\Lumen")
      # Cheap reject: every Lumen route registration goes through `$router`.
      return false unless content.includes?("$router")
      !!content.match(/\$router\s*->\s*(?:get|post|put|patch|delete|options|head|group|addRoute)\s*\(/i)
    end

    private def analyze_routes_content(content : String,
                                       prefix : String,
                                       file_path : String,
                                       include_callee : Bool,
                                       base_line : Int32 = 1,
                                       depth : Int32 = 0,
                                       php_mode : Bool = false) : Array(Endpoint)
      endpoints = [] of Endpoint
      lexer = Noir::PhpLexer.new(content, php_mode: php_mode)
      route_groups = extract_route_groups(content, lexer)
      offsets = Noir::CharOffsets.new(content)

      # 1. Verb routes: $router->get('/path', handler)
      verb_regex = /\$router\s*->\s*(get|post|put|patch|delete|options|head)\s*\(\s*['"]([^'"]+)['"]\s*,/mi
      pos = 0
      loop do
        route_match = offsets.match(verb_regex, pos)
        break unless route_match

        if !lexer.in_code?(offsets.begin(route_match)) || inside_group_body?(offsets.begin(route_match), route_groups)
          pos = offsets.end(route_match)
          next
        end

        method = route_match[1].upcase
        route_path = route_match[2]
        full_path = build_full_path(prefix, route_path)
        route_line = base_line + offsets.line(offsets.begin(route_match)) - 1

        handler_body, next_pos, body_start_line = extract_inline_closure_body(offsets, offsets.end(route_match), base_line)
        params = extract_brace_path_params(full_path)
        params.concat(illuminate_request_params(handler_body)) if handler_body
        params = dedup_params(params)

        details = Details.new(PathInfo.new(file_path, route_line))
        endpoint = Endpoint.new(full_path, method, params, details.dup)
        attach_handler_callees(endpoint, handler_body, file_path, body_start_line) if include_callee
        endpoints << endpoint
        pos = next_pos
      end

      # 2. Generic addRoute: the method may be a string or an array.
      add_route_regex = /\$router\s*->\s*addRoute\s*\(\s*(?:\[([^\]]+)\]|['"]([^'"]+)['"])\s*,\s*['"]([^'"]+)['"]\s*,/mi
      pos = 0
      loop do
        route_match = offsets.match(add_route_regex, pos)
        break unless route_match

        if !lexer.in_code?(offsets.begin(route_match)) || inside_group_body?(offsets.begin(route_match), route_groups)
          pos = offsets.end(route_match)
          next
        end

        methods = if array_methods = route_match[1]?
                    extract_methods_from_array(array_methods)
                  else
                    method = route_match[2]?.try(&.upcase) || ""
                    ANY_ROUTE_HTTP_METHODS.includes?(method) ? [method] : [] of String
                  end
        route_path = route_match[3]
        full_path = build_full_path(prefix, route_path)
        route_line = base_line + offsets.line(offsets.begin(route_match)) - 1

        handler_body, next_pos, body_start_line = extract_inline_closure_body(offsets, offsets.end(route_match), base_line)
        handler_params = handler_body ? illuminate_request_params(handler_body) : [] of Param
        params = extract_brace_path_params(full_path)
        params.concat(handler_params)
        params = dedup_params(params)
        details = Details.new(PathInfo.new(file_path, route_line))

        methods.each do |http_method|
          endpoint = Endpoint.new(full_path, http_method, params.dup, details.dup)
          attach_handler_callees(endpoint, handler_body, file_path, body_start_line) if include_callee
          endpoints << endpoint
        end
        pos = next_pos
      end

      # 3. Recurse into groups so nested route registrations pick up the
      #    accumulated prefix without the outer pass also emitting them.
      if depth >= ROUTE_GROUP_MAX_DEPTH
        record_route_group_depth_skip(file_path) unless route_groups.empty?
      else
        route_groups.each do |group|
          new_prefix = group.prefix.empty? ? prefix : build_full_path(prefix, group.prefix)
          group_base_line = base_line + offsets.line(group.body_start) - 1
          endpoints.concat(analyze_routes_content(group.body, new_prefix, file_path, include_callee, group_base_line, depth + 1, true))
        end
      end

      endpoints
    end

    private def extract_route_groups(content : String, lexer : Noir::PhpLexer) : Array(RouteGroup)
      groups = [] of RouteGroup
      group_regex = /\$router\s*->\s*group\s*\(/mi
      offsets = Noir::CharOffsets.new(content)
      pos = 0

      loop do
        group_match = offsets.match(group_regex, pos)
        break unless group_match

        group_start = offsets.begin(group_match)
        group_end = offsets.end(group_match)
        unless lexer.in_code?(group_start)
          pos = group_end
          next
        end

        info = extract_group_array_and_closure(content, group_end)
        if info
          prefix, body, body_start, body_end, after = info
          groups << RouteGroup.new(prefix, body, body_start, body_end)
          pos = after
        else
          pos = group_end
        end
      end

      groups
    end

    # Walk from just past `$router->group(` through the leading attributes
    # array and into the closure body. Returns nil if the structure looks
    # malformed so the outer loop can skip past safely.
    private def extract_group_array_and_closure(content : String, pos : Int32) : Tuple(String, String, Int32, Int32, Int32)?
      scan_pos = skip_whitespace(content, pos)
      return unless scan_pos < content.size

      attr_prefix = ""

      if content[scan_pos]? == '['
        array_end = find_matching_bracket(content, scan_pos)
        return unless array_end

        attr_text = content[(scan_pos + 1)...array_end]
        attr_prefix = extract_prefix_from_array(attr_text)
        scan_pos = skip_whitespace(content, array_end + 1)
        return unless scan_pos < content.size && content[scan_pos] == ','

        scan_pos = skip_whitespace(content, scan_pos + 1)
      end

      closure_regex = /\A(?:static\s+)?function\s*\([^)]*\)\s*(?:use\s*\([^)]*\)\s*)?(?::\s*[^{=]+)?\{/i
      match = content[scan_pos..].match(closure_regex)
      return unless match

      brace_pos = scan_pos + match[0].size - 1
      body_end = find_matching_php_close_brace(content, brace_pos)
      return unless body_end

      after = body_end + 1
      while after < content.size && content[after].ascii_whitespace?
        after += 1
      end
      after += 1 if after < content.size && content[after] == ')'
      after += 1 if after < content.size && content[after] == ';'

      {attr_prefix, content[(brace_pos + 1)...body_end], brace_pos + 1, body_end, after}
    end

    private def extract_prefix_from_array(attr_text : String) : String
      if m = attr_text.match(/['"]prefix['"]\s*=>\s*['"]([^'"]*)['"]/i)
        return m[1]
      end
      ""
    end

    private def find_matching_bracket(content : String, open_pos : Int32) : Int32?
      # Integer `String#[](Int)` is O(n) on non-ASCII content (one multi-byte
      # char defeats the single-byte optimization), so this char-by-char walk
      # would be O(n²); materialize once and index the array instead.
      chars = content.chars
      return unless open_pos < chars.size && chars[open_pos] == '['

      depth = 0
      in_string = false
      quote = '\0'
      escaped = false
      pos = open_pos

      while pos < chars.size
        char = chars[pos]
        if in_string
          if escaped
            escaped = false
          elsif char == '\\'
            escaped = true
          elsif char == quote
            in_string = false
          end
        elsif char == '"' || char == '\''
          in_string = true
          quote = char
        elsif char == '['
          depth += 1
        elsif char == ']'
          depth -= 1
          return pos if depth == 0
        end
        pos += 1
      end

      nil
    end

    private def inside_group_body?(pos : Int32, groups : Array(RouteGroup)) : Bool
      groups.any? { |group| pos >= group.body_start && pos < group.body_end }
    end

    private def extract_methods_from_array(methods_str : String) : Array(String)
      methods = [] of String
      methods_str.scan(/['"]([^'"]+)['"]/).each do |match|
        method = match[1].upcase
        methods << method if ANY_ROUTE_HTTP_METHODS.includes?(method) && !methods.includes?(method)
      end
      methods
    end
  end
end
