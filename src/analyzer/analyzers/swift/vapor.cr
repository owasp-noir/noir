require "../../engines/swift_engine"
require "../../../miniparsers/swift_callee_extractor"

module Analyzer::Swift
  class Vapor < SwiftEngine
    analyzer_for "swift_vapor"

    # Patterns for route definitions in Vapor:
    # app.get("path") { ... }
    # app.post("path", "segment") { ... }
    # routes.get("path", ":param") { ... }
    # users.get { ... }   (trailing closure, no parens: the receiver's own path)
    # $0.get(...)         (shorthand parameter of `group { ... }`)
    # A receiver segment is an identifier or a shorthand closure param (`$0`).
    SWIFT_RECEIVER   = /(?:\$\d+|[A-Za-z_]\w*)(?:\.(?:\$\d+|[A-Za-z_]\w*))*/
    ROUTE_PATTERN    = /(#{SWIFT_RECEIVER})\.(get|post|put|delete|patch)\s*([({])/
    ON_ROUTE_PATTERN = /(#{SWIFT_RECEIVER})\.on\s*\(/
    # The base may be a dotted receiver (`app.routes.grouped(...)`), an implicit
    # `self` (bare `grouped(...)`), or a single identifier (`router.grouped(...)`).
    GROUP_ASSIGN_PATTERN  = /\b(?:let|var)\s+([A-Za-z_]\w*)\s*=\s*(?:(#{SWIFT_RECEIVER})\.)?grouped\s*\(/
    GROUP_CLOSURE_PATTERN = /(#{SWIFT_RECEIVER})\.group(?:ed)?\s*\(/
    # `app.grouped("a").grouped("b")` — a group call chained onto the previous
    # one; `app.grouped("a").get("b")` — a route verb called straight on a
    # group expression.
    CHAINED_GROUP_PATTERN = /^\s*\.group(?:ed)?\s*\(/
    INLINE_GROUP_PATTERN  = /(#{SWIFT_RECEIVER})\.grouped\s*\(/
    INLINE_VERB_PATTERN   = /^\s*\.(?:(?:get|post|put|delete|patch)\s*[({]|on\s*\()/

    # A function parameter (or binding) typed as a Vapor router:
    # `func routes(_ app: Application)`, `func boot(routes: RoutesBuilder)`,
    # `func boot(router: Router)` (Vapor 3), `let app = Application(...)`.
    # Tracking these makes route detection receiver-aware, so that non-router
    # `.get`/`.delete`/... calls — `Environment.get("DATABASE_URL")`,
    # `model.delete(on: req.db)`, `req.client.get(url)` — stop surfacing as
    # phantom endpoints.
    # The identifier must start at a word boundary. Without this guard, a
    # failed match can retry from every character in a long generated name;
    # a 600 KB identifier before `Router()` made PCRE2's scan take ~80 s.
    ROUTER_PARAM_PATTERN   = /(?<!\w)(?:_\s+)?([A-Za-z_]\w*)\s*:\s*(?:some\s+|any\s+|inout\s+)*(?:RoutesBuilder|Router|Application)\b/
    ROUTER_BINDING_PATTERN = /\b(?:let|var)\s+([A-Za-z_]\w*)\s*=\s*(?:try\s+|await\s+)*Application\b/
    # `extension RoutesBuilder { ... self.get(...) ... }` — inside such an
    # extension `self` (and bare `grouped(...)`, handled by GROUP_ASSIGN_PATTERN)
    # is router-like.
    ROUTER_EXTENSION_PATTERN = /\bextension\s+(?:RoutesBuilder|Router)\b/

    # Gate for `register_router_params`. All three patterns it runs require
    # one of these three words, so a line without any of them cannot
    # contribute a receiver and does not need to be matched at all.
    #
    # That pattern opens with an unanchored `([A-Za-z_]\w*)`, so PCRE2 tries
    # it at every offset of the subject and backtracks the greedy `\w*` on
    # each one — quadratic in the line length. Up to roughly half a megabyte
    # the JIT absorbs it; past that the JIT stack overflows, PCRE2 falls back
    # to the interpreter, and the cost becomes visible all at once: a
    # 600 KB single-line `.swift` file (generated code, a vendored bundle)
    # took 75 s in this one `scan` where 300 KB took milliseconds.
    #
    # A literal union is a plain memchr-class search with no backtracking, and
    # since the full pattern requires one of these three words the gate cannot
    # change what is found.
    ROUTER_TYPE_RE = Regex.union("RoutesBuilder", "Router", "Application")

    # `route_definition?` runs on every scanned line (route detection, param
    # lookahead, body-boundary checks). A verb may take a trailing closure
    # with no parens (`app.get { ... }`). The pattern opens with a literal
    # `.`, so PCRE2 only tries offsets holding one.
    ROUTE_CALL_RE = /\.(?:(?:get|post|put|delete|patch)\s*[({]|on\s*\()/

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      content = read_file_content(path)
      lines = content.lines
      lexer = Noir::SwiftLexer.for(content)
      masked_lines = lexer.masked_lines
      code_lines = lexer.code_lines

      include_callee = callees_needed?
      handler_bodies = named_handler_bodies(lines, masked_lines)
      prefix_by_receiver = {} of String => String
      # variable, depth at which it was bound, prefix it shadowed (nil if new)
      group_prefix_stack = [] of Tuple(String, Int32, String?)
      brace_depth = 0

      # Seed the router-receiver set so route detection is receiver-aware.
      register_router_params(masked_lines, prefix_by_receiver)

      masked_lines.each_with_index do |masked_line, index|
        line = lines[index]
        code_line = code_lines[index]
        register_group_assignment(masked_line, code_line, prefix_by_receiver)
        register_group_closure(masked_line, code_line, prefix_by_receiver, group_prefix_stack, brace_depth)

        route = route_parts(masked_lines, code_lines, index, prefix_by_receiver)
        unless route
          brace_depth = update_group_depth(masked_line, brace_depth, group_prefix_stack, prefix_by_receiver)
          next
        end

        begin
          receiver, method, route_args, inline_prefix = route
          group_prefix = normalized_route_join(prefix_for_receiver(receiver, prefix_by_receiver), inline_prefix)
          route_path = normalized_route_join(group_prefix, parse_route_path(route_args))

          details = Details.new(PathInfo.new(path, index + 1))
          endpoint = Endpoint.new(route_path, method, details)

          extract_path_params(route_path, endpoint)
          # A `use:` handler's params come from its own body; scanning the
          # lines after the route would read unrelated functions.
          unless extract_named_handler_params(masked_line, line, handler_bodies, endpoint)
            extract_function_params(lines, masked_lines, index, endpoint)
          end
          attach_route_callees(lines, masked_lines, index, path, endpoint, handler_bodies) if include_callee

          endpoints << endpoint
        rescue e
          logger.debug "Error processing endpoint: #{e.message}"
        ensure
          brace_depth = update_group_depth(masked_line, brace_depth, group_prefix_stack, prefix_by_receiver)
        end
      end

      endpoints
    end

    # Parse route path from route arguments
    # Examples:
    # "hello" -> /hello
    # "users", ":id" -> /users/:id
    # "api", "users", ":userID" -> /api/users/:userID
    # "todos", Todo.parameter -> /todos/:todo
    # SiteURL.faq.pathComponents -> /SiteURL.faq
    # ":owner", .fragment(.faviconIco) -> /:owner/.fragment(.faviconIco)
    def parse_route_path(route_args : String) : String
      path_segments = [] of String
      swift_top_level_arguments(route_args).each do |seg|
        break if seg.matches?(/^\w+\s*:/)
        next if seg.empty?

        if match = seg.match(/^["']([^"']+)["']/)
          path_segments << match[1]
        elsif unresolved = unresolved_path_segment(seg)
          path_segments << unresolved
        end
      end

      return "/" if path_segments.empty?

      "/" + path_segments.join("/")
    end

    # Path expressions that are not string literals. A call that is not an
    # implicit member (`AuthMiddleware()`, `User.guardMiddleware()`) is
    # middleware, not a path, and stays dropped so
    # `grouped(AuthMiddleware()).grouped("secure")` keeps `/secure`.
    private def unresolved_path_segment(seg : String) : String?
      # Vapor's `Type.parameter` uses the lowercase type name as its route slug.
      if match = seg.match(/^([A-Z][A-Za-z0-9_]*)\.parameter$/)
        return ":#{match[1].downcase}"
      end

      if seg.matches?(/\.pathComponents(?:\(\))?$/)
        name = seg.sub(/\.pathComponents(?:\(\))?$/, "").strip
        return name unless name.empty?
      end

      # Braces would be a path placeholder (`{id}`), so the expression is
      # the segment text. `.fragment(.faviconIco)` stays distinct from
      # `.fragment(.logoPng)` and does not match an arbitrary request.
      seg if seg.starts_with?(".")
    end

    # Check if a line contains a route definition
    private def route_definition?(line : String) : Bool
      line.matches?(ROUTE_CALL_RE)
    end

    # Check if a line is a route definition but not a parameter access
    private def route_definition_line?(line : String) : Bool
      route_definition?(line) &&
        !line.includes?("req.parameters") &&
        !line.includes?("req.query")
    end

    private def attach_route_callees(lines : Array(String),
                                     masked_lines : Array(String),
                                     route_index : Int32,
                                     path : String,
                                     endpoint : Endpoint,
                                     handler_bodies : Hash(String, Tuple(String, Int32)))
      body, start_line = route_body(lines, masked_lines, route_index)
      if body.empty?
        body, start_line = named_handler_body(masked_lines[route_index], lines[route_index], handler_bodies, route_index)
      end
      return if body.empty?

      callees = Noir::SwiftCalleeExtractor.callees_for_body(body, path, start_line)
      Noir::SwiftCalleeExtractor.attach_to(endpoint, callees)
    end

    private def route_body(lines : Array(String), masked_lines : Array(String), route_index : Int32) : Tuple(String, Int32)
      masked_route_line = masked_lines[route_index]
      opening_brace = masked_route_line.index('{')
      return {"", route_index + 2} unless opening_brace

      route_line = lines[route_index]
      first_fragment = route_line[(opening_brace + 1)..]? || ""
      first_masked = masked_route_line[(opening_brace + 1)..]? || ""

      body_lines = [] of String
      brace_count = 1 + first_masked.count('{') - first_masked.count('}')

      if brace_count <= 0
        closing_brace = first_masked.rindex('}')
        first_fragment = first_fragment[0...closing_brace] if closing_brace
        return {first_fragment, route_index + 1}
      end

      body_lines << first_fragment
      index = route_index + 1

      while index < lines.size && brace_count > 0
        line = lines[index]
        stripped = masked_lines[index]
        opens = stripped.count('{')
        closes = stripped.count('}')
        next_brace_count = brace_count + opens - closes

        if next_brace_count <= 0
          if stripped.strip != "}"
            closing = stripped.rindex('}')
            body_lines << (closing ? line[0...closing] : line)
          end
          break
        end

        body_lines << line
        brace_count = next_brace_count

        index += 1
      end

      {body_lines.join("\n"), route_index + 1}
    end

    # The last element is the prefix of a group expression the verb was called
    # on directly (`app.grouped("a").get("b")`), "" otherwise.
    private def route_parts(masked_lines : Array(String), code_lines : Array(String), index : Int32, prefix_by_receiver : Hash(String, String)) : Tuple(String, String, String, String)?
      masked_line = masked_lines[index]?
      return unless masked_line
      return unless route_definition_line?(masked_line)

      masked_line, code_line = joined_route_call(masked_lines, code_lines, index)

      inline_prefix = ""
      if group = masked_line.match(INLINE_GROUP_PATTERN)
        if chain = chain_prefix(masked_line, code_line, "", group.end(0) || 0)
          rest_masked = masked_line[(chain[1] + 1)..]? || ""
          if rest_masked.matches?(INLINE_VERB_PATTERN)
            rest_code = code_line[(chain[1] + 1)..]? || ""
            # Re-read the line as if the verb were called on the base receiver.
            masked_line = "#{masked_line[0...(group.begin(0) || 0)]}#{group[1]}#{rest_masked.lstrip}"
            code_line = "#{code_line[0...(group.begin(0) || 0)]}#{group[1]}#{rest_code.lstrip}"
            inline_prefix = chain[0]
          end
        end
      end

      if match = masked_line.match(ON_ROUTE_PATTERN)
        return unless router_like?(match[1], prefix_by_receiver)

        args = call_arguments(code_line, match.end(0) || 0, masked_line)
        return unless args

        route_args = args[0]
        method_match = route_args.match(/^\s*\.(GET|POST|PUT|DELETE|PATCH|OPTIONS|HEAD)\s*,([\s\S]*)$/)
        return unless method_match

        return {match[1], method_match[1], method_match[2], inline_prefix}
      end

      if match = masked_line.match(ROUTE_PATTERN)
        return unless router_like?(match[1], prefix_by_receiver)
        # `users.get { req in ... }` takes no path arguments.
        return {match[1], match[2].upcase, "", inline_prefix} if match[3] == "{"

        args = call_arguments(code_line, match.end(0) || 0, masked_line)
        return unless args

        return {match[1], match[2].upcase, args[0], inline_prefix}
      end

      nil
    end

    # `.on(` / `.get(` may close on a later line. `call_arguments` reads one
    # string, so fold following lines until the paren balances. The cap keeps
    # an unclosed `(` from swallowing the rest of the file.
    private def joined_route_call(masked_lines : Array(String), code_lines : Array(String), index : Int32) : Tuple(String, String)
      masked_line = masked_lines[index]
      code_line = code_lines[index]
      match = masked_line.match(ROUTE_CALL_RE)
      return {masked_line, code_line} unless match

      open_at = match.end(0) || 0
      return {masked_line, code_line} unless open_at > 0 && masked_line[open_at - 1] == '('
      return {masked_line, code_line} if call_arguments(code_line, open_at, masked_line)

      parts_m = [masked_line]
      parts_c = [code_line]
      next_index = index + 1
      while next_index < masked_lines.size && next_index - index < 40
        parts_m << masked_lines[next_index]
        parts_c << code_lines[next_index]
        joined_m = parts_m.join('\n')
        joined_c = parts_c.join('\n')
        return {joined_m, joined_c} if call_arguments(joined_c, open_at, joined_m)
        next_index += 1
      end

      {masked_line, code_line}
    end

    # A `.get`/`.post`/... call counts as a route only when its receiver is a
    # known router: a tracked `.grouped(...)` variable, a closure-group var,
    # or a `RoutesBuilder`/`Router`/`Application`-typed parameter/binding.
    #
    # Only the receiver's last segment counts, so a service hanging off a
    # router (`app.client.post(url)`, `app.cache.get(k)`, `app.redis.get(k)`)
    # is not a route. `app.routes` is the one member that is still a router:
    # `Application#routes` is a `RoutesBuilder`.
    private def router_like?(receiver : String, prefix_by_receiver : Hash(String, String)) : Bool
      parts = receiver.split('.')
      return true if prefix_by_receiver.has_key?(parts.last)

      parts.size > 1 && parts.last == "routes" && prefix_by_receiver.has_key?(parts[-2])
    end

    # File-wide pre-pass: register every router-typed parameter/binding so the
    # main scan can gate route detection on a router-like receiver. Covers
    # `Router`/`RoutesBuilder`/`Application` parameters, `Application` bindings,
    # and `self` inside a `RoutesBuilder`/`Router` extension. (`.grouped(...)`
    # variables — qualified or implicit-`self` — are tracked separately by
    # `register_group_assignment`.)
    private def register_router_params(code_lines : Array(String), prefix_by_receiver : Hash(String, String))
      code_lines.each do |stripped|
        next unless stripped.matches?(ROUTER_TYPE_RE)

        stripped.scan(ROUTER_PARAM_PATTERN) do |match|
          prefix_by_receiver[match[1]] ||= ""
        end
        if binding = stripped.match(ROUTER_BINDING_PATTERN)
          prefix_by_receiver[binding[1]] ||= ""
        end
        prefix_by_receiver["self"] ||= "" if stripped.matches?(ROUTER_EXTENSION_PATTERN)
      end
    end

    private def register_group_assignment(masked_line : String, code_line : String, prefix_by_receiver : Hash(String, String))
      match = masked_line.match(GROUP_ASSIGN_PATTERN)
      return unless match

      variable = match[1]
      # `base` is absent for an implicit-`self` `grouped(...)` (a RoutesBuilder
      # extension): the new group then inherits the empty root prefix.
      base_prefix = (base = match[2]?) ? prefix_for_receiver(base, prefix_by_receiver) : ""
      chain = chain_prefix(masked_line, code_line, base_prefix, match.end(0) || 0)
      return unless chain

      prefix_by_receiver[variable] = chain[0]
    end

    # Accumulates the prefix of a `.grouped(...)`/`.group(...)` call and every
    # group call chained onto it. `args_start` is just past the first call's
    # `(`. Returns the joined prefix and the index of the last call's `)`.
    private def chain_prefix(masked_line : String, code_line : String, base_prefix : String, args_start : Int32) : Tuple(String, Int32)?
      args = call_arguments(code_line, args_start, masked_line)
      return unless args

      prefix = normalized_route_join(base_prefix, parse_route_path(args[0]))
      close = args[1]
      while (rest_masked = masked_line[(close + 1)..]?) && (next_call = rest_masked.match(CHAINED_GROUP_PATTERN))
        more = call_arguments(code_line, close + 1 + (next_call.end(0) || 0), masked_line)
        break unless more

        prefix = normalized_route_join(prefix, parse_route_path(more[0]))
        close = more[1]
      end

      {prefix, close}
    end

    private def register_group_closure(masked_line : String,
                                       code_line : String,
                                       prefix_by_receiver : Hash(String, String),
                                       group_prefix_stack : Array(Tuple(String, Int32, String?)),
                                       brace_depth : Int32)
      match = masked_line.match(GROUP_CLOSURE_PATTERN)
      return unless match

      base = match[1]
      chain = chain_prefix(masked_line, code_line, prefix_for_receiver(base, prefix_by_receiver), match.end(0) || 0)
      return unless chain

      after_call = masked_line[(chain[1] + 1)..]? || ""
      variable = if named = after_call.match(/^\s*\{\s*([A-Za-z_]\w*)\s+in\b/)
                   named[1]
                 elsif after_call.matches?(/^\s*\{/)
                   # No parameter name: the group receiver inside the closure is `$0`.
                   "$0"
                 else
                   return
                 end

      previous = prefix_by_receiver[variable]?
      prefix_by_receiver[variable] = chain[0]
      group_prefix_stack << {variable, brace_depth + 1, previous}
    end

    private def update_group_depth(masked_line : String,
                                   brace_depth : Int32,
                                   group_prefix_stack : Array(Tuple(String, Int32, String?)),
                                   prefix_by_receiver : Hash(String, String)) : Int32
      depth = brace_depth + masked_line.count('{') - masked_line.count('}')

      while !group_prefix_stack.empty? && depth < group_prefix_stack.last[1]
        variable, _, previous = group_prefix_stack.pop
        if previous
          prefix_by_receiver[variable] = previous
        else
          prefix_by_receiver.delete(variable)
        end
      end

      depth
    end

    private def extract_named_handler_params(masked_route_line : String,
                                             route_line : String,
                                             handler_bodies : Hash(String, Tuple(String, Int32)),
                                             endpoint : Endpoint) : Bool
      handler_name = route_handler_name(masked_route_line)
      return false unless handler_name

      body = swift_handler_body(handler_name, handler_bodies)
      return true unless body

      existing_path_params = Set(String).new
      endpoint.params.each do |p|
        existing_path_params.add(p.name) if p.param_type == "path"
      end

      body_lines = body[0].lines
      body_code_lines = Noir::SwiftLexer.for(body[0]).masked_lines
      body_lines.each_with_index do |line, index|
        extract_params_from_line(line, body_code_lines[index]? || line, endpoint, existing_path_params)
      end
      true
    end

    private def extract_params_from_line(line : String,
                                         masked_line : String,
                                         endpoint : Endpoint,
                                         existing_path_params : Set(String))
      # Extract query parameters from req.query
      if masked_line.includes?("req.query[") || masked_line.includes?("req.query.get(")
        line.scan(/req\.query\[["']([^"']+)["']\]/) do |match|
          next unless swift_call_in_code?(line, masked_line, match, "req.query")
          query_name = match[1]
          endpoint.push_param(Param.new(query_name, "", "query"))
        end
        line.scan(/req\.query\.get\(["']([^"']+)["']\)/) do |match|
          next unless swift_call_in_code?(line, masked_line, match, "req.query")
          query_name = match[1]
          endpoint.push_param(Param.new(query_name, "", "query"))
        end
      end

      # Extract body parameters from req.content.decode
      if masked_line.includes?("req.content.decode(") || masked_line.includes?("try req.content.decode")
        endpoint.push_param(Param.new("body", "", "json"))
      end

      # Extract headers from req.headers
      if masked_line.includes?("req.headers[")
        line.scan(/req\.headers\[["']([^"']+)["']\]/) do |match|
          next unless swift_call_in_code?(line, masked_line, match, "req.headers")
          header_name = match[1]
          endpoint.push_param(Param.new(header_name, "", "header"))
        end
      end

      # Extract cookies from req.cookies
      if masked_line.includes?("req.cookies[")
        line.scan(/req\.cookies\[["']([^"']+)["']\]/) do |match|
          next unless swift_call_in_code?(line, masked_line, match, "req.cookies")
          cookie_name = match[1]
          endpoint.push_param(Param.new(cookie_name, "", "cookie"))
        end
      end

      # Extract path parameters from req.parameters.get
      if masked_line.includes?("req.parameters.get(")
        line.scan(/req\.parameters\.get\(["']([^"']+)["']\)/) do |match|
          next unless swift_call_in_code?(line, masked_line, match, "req.parameters")
          param_name = match[1]
          if !existing_path_params.includes?(param_name)
            endpoint.push_param(Param.new(param_name, "", "path"))
            existing_path_params.add(param_name)
          end
        end
      end
    end

    private def named_handler_body(masked_route_line : String,
                                   route_line : String,
                                   handler_bodies : Hash(String, Tuple(String, Int32)),
                                   route_index : Int32) : Tuple(String, Int32)
      handler_name = route_handler_name(masked_route_line)
      return {"", route_index + 2} unless handler_name

      swift_handler_body(handler_name, handler_bodies) || {"", route_index + 2}
    end

    private def route_handler_name(masked_route_line : String) : String?
      # `self.create` / `TodoController.index` name the method `create` / `index`.
      if match = masked_route_line.match(/\buse:\s*(?:self\.)?([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*)/)
        return match[1]
      end

      nil
    end
  end
end
