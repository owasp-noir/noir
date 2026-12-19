require "../../../models/analyzer"
require "../../../miniparsers/zig_callee_extractor"

module Analyzer::Zig
  # Zig's standard `std.http.Server` has no routing DSL. Applications usually
  # branch on `request.head.target` and `request.head.method` after
  # `receiveHead()`, then call `request.respond(...)` or a handler function.
  class Http < Analyzer
    analyzer_for "zig_http"

    TARGET_ASSIGN_RE = /(?:const|var)\s+([A-Za-z_]\w*)\s*(?::\s*[^=;]+)?=\s*([A-Za-z_]\w*(?:\s*\.\s*[A-Za-z_]\w*)*)\s*;/

    TARGET_EQL_RE      = /std\s*\.\s*mem\s*\.\s*eql\s*\(\s*u8\s*,\s*([A-Za-z_]\w*(?:\s*\.\s*[A-Za-z_]\w*)*)\s*,\s*"((?:[^"\\]|\\.)*)"\s*\)/
    PATH_EQL_RE        = /std\s*\.\s*mem\s*\.\s*eql\s*\(\s*u8\s*,\s*"((?:[^"\\]|\\.)*)"\s*,\s*([A-Za-z_]\w*(?:\s*\.\s*[A-Za-z_]\w*)*)\s*\)/
    TARGET_EQUALS_RE   = /([A-Za-z_]\w*(?:\s*\.\s*[A-Za-z_]\w*)*)\s*==\s*"((?:[^"\\]|\\.)*)"/
    PATH_EQUALS_RE     = /"((?:[^"\\]|\\.)*)"\s*==\s*([A-Za-z_]\w*(?:\s*\.\s*[A-Za-z_]\w*)*)/
    METHOD_EQUALS_RE   = /([A-Za-z_]\w*(?:\s*\.\s*[A-Za-z_]\w*)*)\s*==\s*\.([A-Za-z_]\w*)/
    METHOD_REVERSED_RE = /\.([A-Za-z_]\w*)\s*==\s*([A-Za-z_]\w*(?:\s*\.\s*[A-Za-z_]\w*)*)/
    SWITCH_RE          = /switch\s*\(\s*([A-Za-z_]\w*(?:\s*\.\s*[A-Za-z_]\w*)*)\s*\)\s*\{/
    SWITCH_PRONG_RE    = /\.([A-Za-z_]\w*)\s*=>\s*\{/
    TARGET_PRONG_RE    = /"((?:[^"\\]|\\.)*)"\s*=>/
    IF_RE              = /(?:^|[^A-Za-z0-9_])if\s*\(/

    # Whole-file detection gate, evaluated once per `.zig` file. `String#matches?`
    # (PCRE2 JIT) is faster than the naive `String#includes?` char scan, and
    # `STD_IMPORT_RE` folds the two-way OR into a single scan. Each matcher is
    # equivalent to the literal substring test it replaces.
    STD_HTTP_SERVER_RE = /std\.http\.Server/
    STD_IMPORT_RE      = Regex.union("@import(\"std\")", "std.http")
    RECEIVE_HEAD_RE    = /\.receiveHead\(/
    HEAD_TARGET_RE     = /\.head\.target/
    RESPOND_RE         = /\.respond\(/

    alias IfBlock = NamedTuple(cond_start: Int32, cond_end: Int32, body_open: Int32, body_close: Int32)
    alias MethodContext = NamedTuple(method: String, body_open: Int32, body_close: Int32)
    alias RouteHit = NamedTuple(url: String, offset: Int32)
    alias RouteBlock = NamedTuple(url: String, offset: Int32, body_start: Int32, body_end: Int32)
    alias FunctionAliasScope = NamedTuple(body_open: Int32, body_close: Int32, target_aliases: Set(String), method_aliases: Set(String))

    def analyze
      include_callee = callees_needed?

      all_files.each do |path|
        next unless path.ends_with?(".zig")
        next if Noir::ZigCalleeExtractor.vendored_framework_path?(base_relative_path(path))
        content = read_file_content(path)
        next unless std_http_server_file?(content)
        process_file(path, content, include_callee)
      end

      @result
    end

    private def std_http_server_file?(content : String) : Bool
      return true if content.matches?(STD_HTTP_SERVER_RE)

      has_std = content.matches?(STD_IMPORT_RE)
      has_server_flow = content.matches?(RECEIVE_HEAD_RE) && content.matches?(HEAD_TARGET_RE)
      has_response = content.matches?(RESPOND_RE)

      has_std && has_server_flow && has_response
    end

    private def process_file(path : String, content : String, include_callee : Bool)
      prepared = Noir::ZigCalleeExtractor.prepare(content)
      text = prepared[:comments]
      stripped = prepared[:non_code]
      chars = prepared[:non_code_chars]
      line_starts = prepared[:line_starts]
      text_chars = text.chars
      test_blocks = Noir::ZigCalleeExtractor.test_block_ranges(stripped)
      functions = Noir::ZigCalleeExtractor.function_table_from(chars, path, line_starts)
      function_alias_scopes = functions.map do |fn|
        body = stripped[(fn[:open] + 1)...fn[:close]]? || ""
        {
          body_open:      fn[:open],
          body_close:     fn[:close],
          target_aliases: aliases_for(body, ".head.target"),
          method_aliases: aliases_for(body, ".head.method"),
        }
      end
      if_blocks = collect_if_blocks(stripped, chars)
      method_contexts = collect_method_contexts(stripped, chars, if_blocks, function_alias_scopes)
      callee_cache = {} of Tuple(Int32, Int32) => Array(Noir::ZigCalleeExtractor::Entry)
      seen = Set(String).new

      collect_route_hits(text, function_alias_scopes).each do |hit|
        offset = hit[:offset]
        next if Noir::ZigCalleeExtractor.in_test_block?(offset, test_blocks)
        branch = if_blocks.find { |block| offset >= block[:cond_start] && offset <= block[:cond_end] }
        next if branch.nil?

        condition = slice(chars, branch[:cond_start], branch[:cond_end])
        methods = methods_from_condition(condition, method_aliases_at(branch[:cond_start], function_alias_scopes))
        methods.concat(methods_from_context(offset, method_contexts)) if methods.empty?
        methods << "ANY" if methods.empty?
        methods.each do |method|
          key = "#{method} #{hit[:url]}"
          next if seen.includes?(key)
          seen << key

          emit_range(path, text, text_chars, chars, line_starts, hit[:offset], hit[:url], method, branch[:body_open] + 1, branch[:body_close], callee_cache, include_callee)
        end
      end

      collect_target_switch_routes(text, text_chars, stripped, chars, function_alias_scopes).each do |route|
        offset = route[:offset]
        next if Noir::ZigCalleeExtractor.in_test_block?(offset, test_blocks)
        route_method_contexts = method_contexts.select do |context|
          context[:body_open] >= route[:body_start] && context[:body_close] <= route[:body_end]
        end

        if route_method_contexts.empty?
          methods = methods_from_context(offset, method_contexts)
          methods << "ANY" if methods.empty?
          methods.each do |method|
            key = "#{method} #{route[:url]}"
            next if seen.includes?(key)
            seen << key

            emit_range(path, text, text_chars, chars, line_starts, offset, route[:url], method, route[:body_start], route[:body_end], callee_cache, include_callee)
          end
        else
          route_method_contexts.each do |context|
            method = context[:method]
            key = "#{method} #{route[:url]}"
            next if seen.includes?(key)
            seen << key

            emit_range(path, text, text_chars, chars, line_starts, offset, route[:url], method, context[:body_open] + 1, context[:body_close], callee_cache, include_callee)
          end
        end
      end
    end

    private def aliases_for(text : String, suffix : String) : Set(String)
      aliases = Set(String).new
      changed = true

      while changed
        changed = false
        text.scan(TARGET_ASSIGN_RE) do |m|
          name = m[1]
          expr = normalize_expr(m[2])
          next unless expr.ends_with?(suffix) || aliases.includes?(expr)
          next if aliases.includes?(name)
          aliases << name
          changed = true
        end
      end

      aliases
    end

    private def collect_route_hits(text : String, function_alias_scopes : Array(FunctionAliasScope)) : Array(RouteHit)
      hits = [] of RouteHit

      text.scan(TARGET_EQL_RE) do |m|
        next unless target_expr?(m[1], function_alias_scopes, m.begin(0) || 0)
        add_route_hit(hits, m[2], m.begin(0) || 0)
      end

      text.scan(PATH_EQL_RE) do |m|
        next unless target_expr?(m[2], function_alias_scopes, m.begin(0) || 0)
        add_route_hit(hits, m[1], m.begin(0) || 0)
      end

      text.scan(TARGET_EQUALS_RE) do |m|
        next unless target_expr?(m[1], function_alias_scopes, m.begin(0) || 0)
        add_route_hit(hits, m[2], m.begin(0) || 0)
      end

      text.scan(PATH_EQUALS_RE) do |m|
        next unless target_expr?(m[2], function_alias_scopes, m.begin(0) || 0)
        add_route_hit(hits, m[1], m.begin(0) || 0)
      end

      hits
    end

    private def collect_target_switch_routes(text : String, text_chars : Array(Char), stripped : String, chars : Array(Char), function_alias_scopes : Array(FunctionAliasScope)) : Array(RouteBlock)
      routes = [] of RouteBlock

      stripped.scan(SWITCH_RE) do |m|
        expr = m[1]
        next unless target_expr?(expr, function_alias_scopes, m.begin(0) || 0)
        switch_open = (m.end(0) || 0) - 1
        switch_close = Noir::ZigCalleeExtractor.find_matching(chars, switch_open, '{', '}')
        next if switch_close.nil?

        prong_depths = switch_body_depths(chars, switch_open, switch_close)
        switch_body = slice(text_chars, switch_open + 1, switch_close)
        switch_body.scan(TARGET_PRONG_RE) do |pm|
          next unless (prong_depths[pm.begin(0) || 0]? || 1) == 0
          url = unescape_string(pm[1])
          next unless url.starts_with?("/")

          literal_offset = switch_open + 1 + (pm.begin(1) || 0) - 1
          expr_start = next_non_space(chars, switch_open + 1 + (pm.end(0) || 0))
          next if expr_start.nil?

          if chars[expr_start] == '{'
            body_close = Noir::ZigCalleeExtractor.find_matching(chars, expr_start, '{', '}')
            next if body_close.nil?
            routes << {url: url, offset: literal_offset, body_start: expr_start + 1, body_end: body_close}
          else
            body_end = switch_prong_expression_end(chars, expr_start, switch_close)
            routes << {url: url, offset: literal_offset, body_start: expr_start, body_end: body_end}
          end
        end
      end

      routes
    end

    private def add_route_hit(hits : Array(RouteHit), raw_url : String, offset : Int32)
      url = unescape_string(raw_url)
      return unless url.starts_with?("/")
      hits << {url: url, offset: offset}
    end

    private def collect_if_blocks(stripped : String, chars : Array(Char)) : Array(IfBlock)
      blocks = [] of IfBlock

      stripped.scan(IF_RE) do |m|
        open_paren = (m.end(0) || 0) - 1
        close_paren = Noir::ZigCalleeExtractor.find_matching(chars, open_paren, '(', ')')
        next if close_paren.nil?
        body_open = next_block_brace(chars, close_paren + 1)
        next if body_open.nil?
        body_close = Noir::ZigCalleeExtractor.find_matching(chars, body_open, '{', '}')
        next if body_close.nil?

        blocks << {
          cond_start: open_paren + 1,
          cond_end:   close_paren,
          body_open:  body_open,
          body_close: body_close,
        }
      end

      blocks
    end

    private def collect_method_contexts(stripped : String, chars : Array(Char), if_blocks : Array(IfBlock), function_alias_scopes : Array(FunctionAliasScope)) : Array(MethodContext)
      contexts = [] of MethodContext

      if_blocks.each do |block|
        condition = slice(chars, block[:cond_start], block[:cond_end])
        methods_from_condition(condition, method_aliases_at(block[:cond_start], function_alias_scopes)).each do |method|
          contexts << {method: method, body_open: block[:body_open], body_close: block[:body_close]}
        end
      end

      stripped.scan(SWITCH_RE) do |m|
        expr = m[1]
        next unless method_expr?(expr, method_aliases_at(m.begin(0) || 0, function_alias_scopes))
        switch_open = (m.end(0) || 0) - 1
        switch_close = Noir::ZigCalleeExtractor.find_matching(chars, switch_open, '{', '}')
        next if switch_close.nil?

        prong_depths = switch_body_depths(chars, switch_open, switch_close)
        switch_body = slice(chars, switch_open + 1, switch_close)
        switch_body.scan(SWITCH_PRONG_RE) do |pm|
          next unless (prong_depths[pm.begin(0) || 0]? || 1) == 0
          body_open = switch_open + 1 + (pm.end(0) || 0) - 1
          body_close = Noir::ZigCalleeExtractor.find_matching(chars, body_open, '{', '}')
          next if body_close.nil?
          contexts << {method: normalize_method(pm[1]), body_open: body_open, body_close: body_close}
        end
      end

      contexts
    end

    private def methods_from_condition(condition : String, method_vars : Set(String)) : Array(String)
      matches = [] of Tuple(Int32, String)
      condition.scan(METHOD_EQUALS_RE) do |m|
        next unless method_expr?(m[1], method_vars)
        matches << {m.begin(0) || 0, normalize_method(m[2])}
      end

      condition.scan(METHOD_REVERSED_RE) do |m|
        next unless method_expr?(m[2], method_vars)
        matches << {m.begin(0) || 0, normalize_method(m[1])}
      end

      matches.sort_by! { |match| match[0] }
      matches.map { |match| match[1] }.uniq!
    end

    private def methods_from_context(offset : Int32, contexts : Array(MethodContext)) : Array(String)
      best_width = Int32::MAX
      methods = [] of String
      contexts.each do |context|
        next unless offset > context[:body_open] && offset < context[:body_close]
        width = context[:body_close] - context[:body_open]
        if width < best_width
          best_width = width
          methods.clear
        end
        methods << context[:method] if width == best_width && !methods.includes?(context[:method])
      end
      methods
    end

    private def emit_range(path : String, text : String, text_chars : Array(Char), chars : Array(Char), line_starts : Array(Int32), offset : Int32, url : String, method : String, body_start : Int32, body_end : Int32, callee_cache : Hash(Tuple(Int32, Int32), Array(Noir::ZigCalleeExtractor::Entry)), include_callee : Bool)
      line = Noir::ZigCalleeExtractor.line_at(line_starts, offset)
      endpoint = Endpoint.new(url, method, Noir::URLPath.params(url, Noir::URLPath::COLON_IDENT), Details.new(PathInfo.new(path, line)))

      if include_callee
        key = {body_start, body_end}
        callees = callee_cache[key]? || begin
          body = slice(chars, body_start, body_end)
          body_line = Noir::ZigCalleeExtractor.line_at(line_starts, body_start)
          callee_cache[key] = Noir::ZigCalleeExtractor.callees_for_body(body, path, body_line)
        end
        Noir::ZigCalleeExtractor.attach_to(endpoint, callees) unless callees.empty?
      end

      @result << endpoint
    end

    private def target_expr?(expr : String, function_alias_scopes : Array(FunctionAliasScope), offset : Int32) : Bool
      normalized = normalize_expr(expr)
      return true if normalized.ends_with?(".head.target")

      best_width = Int32::MAX
      aliases = Set(String).new
      function_alias_scopes.each do |scope|
        next unless offset > scope[:body_open] && offset < scope[:body_close]
        width = scope[:body_close] - scope[:body_open]
        next unless width < best_width
        best_width = width
        aliases = scope[:target_aliases]
      end
      aliases.includes?(normalized)
    end

    private def method_aliases_at(offset : Int32, function_alias_scopes : Array(FunctionAliasScope)) : Set(String)
      best_width = Int32::MAX
      aliases = Set(String).new
      function_alias_scopes.each do |scope|
        next unless offset > scope[:body_open] && offset < scope[:body_close]
        width = scope[:body_close] - scope[:body_open]
        next unless width < best_width
        best_width = width
        aliases = scope[:method_aliases]
      end
      aliases
    end

    private def method_expr?(expr : String, method_vars : Set(String)) : Bool
      normalized = normalize_expr(expr)
      normalized.ends_with?(".head.method") || method_vars.includes?(normalized)
    end

    private def normalize_expr(expr : String) : String
      expr.gsub(/\s+/, "")
    end

    private def normalize_method(method : String) : String
      method.upcase
    end

    private def next_block_brace(chars : Array(Char), from : Int32) : Int32?
      i = from
      n = chars.size

      while i < n
        ch = chars[i]
        return i if ch == '{'
        return if ch == ';'
        i += 1
      end

      nil
    end

    private def next_non_space(chars : Array(Char), from : Int32) : Int32?
      i = from
      n = chars.size

      while i < n
        return i unless chars[i].whitespace?
        i += 1
      end

      nil
    end

    private def switch_prong_expression_end(chars : Array(Char), from : Int32, switch_close : Int32) : Int32
      paren_depth = 0
      bracket_depth = 0
      brace_depth = 0
      i = from

      while i < switch_close
        case chars[i]
        when '('
          paren_depth += 1
        when ')'
          paren_depth -= 1 if paren_depth > 0
        when '['
          bracket_depth += 1
        when ']'
          bracket_depth -= 1 if bracket_depth > 0
        when '{'
          brace_depth += 1
        when '}'
          brace_depth -= 1 if brace_depth > 0
        when ','
          return i if paren_depth == 0 && bracket_depth == 0 && brace_depth == 0
        end
        i += 1
      end

      switch_close
    end

    private def switch_body_depths(chars : Array(Char), switch_open : Int32, switch_close : Int32) : Array(Int32)
      depths = Array(Int32).new(switch_close - switch_open - 1)
      depth = 0
      i = switch_open + 1
      while i < switch_close
        depths << depth
        case chars[i]
        when '{'
          depth += 1
        when '}'
          depth -= 1 if depth > 0
        end
        i += 1
      end
      depths
    end

    private def unescape_string(value : String) : String
      value.gsub("\\\"", "\"").gsub("\\\\", "\\")
    end

    private def slice(chars : Array(Char), start : Int32, stop : Int32) : String
      return "" if start >= stop

      String.build do |io|
        idx = start
        while idx < stop && idx < chars.size
          io << chars[idx]
          idx += 1
        end
      end
    end
  end
end
