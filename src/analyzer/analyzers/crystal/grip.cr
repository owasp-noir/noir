require "../../engines/crystal_engine"
require "../../../utils/url_path"

module Analyzer::Crystal
  class Grip < CrystalEngine
    analyzer_for "crystal_grip"

    # Only files inside a project whose `shard.yml` depends on `grip`.
    # See `CrystalEngine#shard_dependencies` — `get "/path"` is the same
    # line in Kemal, Grip and Amber, so the manifest is what tells the
    # frameworks apart.
    protected def shard_dependencies : Array(String)
      ["grip"]
    end

    # One combined PCRE2 scan replaces the previous 7 sequential per-verb
    # matchers. Grip requires whitespace after the verb (`get "/x"`, not
    # `get("/x")`) — the `\s+` keeps that shape, so `input "/x"` still
    # cannot be read as `put "/x"`.
    GRIP_ROUTE_RE = /(?:^|[^.\w])(get|post|put|patch|delete|options|head)\s+['"](.+?)['"]/

    SCOPE_OPEN_RE = /^(\s*)scope\s+['"](.+?)['"].*\bdo\b/
    SCOPE_END_RE  = /^(\s*)end\b/
    WS_ROUTE_RE   = /(?:^|[^.\w])ws\s+['"](.+?)['"]/

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint

      lines = mask_crystal_heredocs(read_file_content(path).lines)

      include_callee = callees_needed?
      actions = include_callee ? collect_controller_actions(lines, path) : Hash(String, Array(Noir::CrystalCalleeExtractor::Entry)).new
      last_endpoint = Endpoint.new("", "")
      scope_stack = [] of NamedTuple(prefix: String, indent: Int32)
      param_lines = crystal_param_lines(lines)

      lines.each_with_index do |raw_line, index|
        # Grip was the one Crystal analyzer matching routes on raw source:
        # a comment like `# TODO: add a delete "/users/:id" route` parsed as
        # a live route, and `context.fetch_query_params["x"]` written in a
        # comment became a real param. Every sibling analyzer (kemal, amber,
        # lucky, marten, http) strips first — and this file already did so
        # for callee collection below, just not here. `strip_comment` keeps
        # leading whitespace, so the scope-indentation match still lines up.
        line = Noir::CrystalCalleeExtractor.strip_comment(raw_line)
        details = Details.new(PathInfo.new(path, index + 1))

        # Open a scope block, recording its indentation.
        if line.includes?("scope") && (scope_match = line.match(SCOPE_OPEN_RE))
          scope_stack << {prefix: scope_match[2], indent: scope_match[1].size}
          next
        end

        # Close the innermost scope only when an `end` lines up with the
        # indentation of the `scope ... do` that opened it; inner if/case/def/do
        # `end`s sit at a deeper indent and must not pop the scope.
        unless scope_stack.empty?
          if line.includes?("end") && (end_match = line.match(SCOPE_END_RE))
            if end_match[1].size == scope_stack.last[:indent]
              scope_stack.pop
              next
            end
          end
        end

        current_scopes = scope_stack.map(&.[:prefix])

        # Parse HTTP method calls
        endpoint = line_to_endpoint(line, current_scopes)
        unless endpoint.method.empty?
          endpoint.details = details
          attach_route_callees(endpoint, line, actions) if include_callee
          endpoints << endpoint
          last_endpoint = endpoint
        end

        # Parse parameters
        param = line_to_param(param_lines[index])
        unless param.name.empty?
          unless last_endpoint.method.empty?
            last_endpoint.push_param(param)
          end
        end

        # Parse WebSocket routes
        ws_endpoint = line_to_websocket(line, current_scopes)
        unless ws_endpoint.url.empty?
          ws_endpoint.details = details
          attach_websocket_callees(ws_endpoint, line, actions) if include_callee
          endpoints << ws_endpoint
        end
      end

      endpoints
    end

    private def collect_controller_actions(lines : Array(String), path : String) : Hash(String, Array(Noir::CrystalCalleeExtractor::Entry))
      actions = Hash(String, Array(Noir::CrystalCalleeExtractor::Entry)).new
      scope_stack = [] of Tuple(String, String)

      lines.each_with_index do |line, index|
        stripped = Noir::CrystalCalleeExtractor.strip_comment(line).strip

        if stripped == "end" || stripped.starts_with?("end ")
          scope_stack.pop? unless scope_stack.empty?
          next
        end

        if module_match = stripped.match(/^module\s+([A-Za-z_]\w*(?:::[A-Za-z_]\w*)*)\b/)
          scope_stack << {"module", qualified_crystal_const(module_match[1], scope_stack)}
          next
        end

        if class_match = stripped.match(/^class\s+([A-Za-z_]\w*(?:::[A-Za-z_]\w*)*)\b/)
          scope_stack << {"class", qualified_crystal_const(class_match[1], scope_stack)}
          next
        end

        if (current_class = current_direct_crystal_class(scope_stack)) &&
           (def_match = stripped.match(/^(?:(?:private|protected)\s+)?def\s+([A-Za-z_]\w*[!?=]?)/))
          method_body = extract_crystal_def_block(lines, index)
          if method_body
            body, body_start_line = method_body
            callees = Noir::CrystalCalleeExtractor.callees_for_body(body, path, body_start_line)
            actions[controller_action_key(current_class, def_match[1])] = callees
          end
          scope_stack << {"block", ""} unless stripped.match(/\bend\b/)
          next
        end

        crystal_do_block_open_delta(stripped).times do
          scope_stack << {"block", ""}
        end
      end

      actions
    end

    private def qualified_crystal_const(name : String, scope_stack : Array(Tuple(String, String))) : String
      return name if name.includes?("::")

      prefix = current_crystal_const_scope(scope_stack)
      prefix.empty? ? name : "#{prefix}::#{name}"
    end

    private def current_crystal_const_scope(scope_stack : Array(Tuple(String, String))) : String
      scope_stack.reverse_each do |kind, name|
        return name if kind == "module" || kind == "class"
      end

      ""
    end

    private def current_direct_crystal_class(scope_stack : Array(Tuple(String, String))) : String?
      return if scope_stack.empty?
      kind, name = scope_stack.last
      return unless kind == "class"

      name
    end

    private def attach_route_callees(endpoint : Endpoint,
                                     line : String,
                                     actions : Hash(String, Array(Noir::CrystalCalleeExtractor::Entry)))
      route_target = extract_route_target(line)
      return unless route_target

      controller, action = route_target
      if callees = actions[controller_action_key(controller, action)]?
        attach_crystal_callees(endpoint, callees)
      end
    end

    private def attach_websocket_callees(endpoint : Endpoint,
                                         line : String,
                                         actions : Hash(String, Array(Noir::CrystalCalleeExtractor::Entry)))
      route_target = extract_websocket_target(line)
      return unless route_target

      controller, action = route_target
      if callees = actions[controller_action_key(controller, action)]?
        attach_crystal_callees(endpoint, callees)
      end
    end

    private def extract_route_target(line : String) : Tuple(String, String)?
      if match = line.match(/\b(get|post|put|patch|delete|options|head)\s+['"][^'"]+['"]\s*,\s*([A-Za-z_]\w*(?:::[A-Za-z_]\w*)*)(?:\s*,\s*as:\s*:(\w+))?/)
        action = match[3]? || match[1]
        {match[2], action}
      end
    end

    private def extract_websocket_target(line : String) : Tuple(String, String)?
      if match = line.match(/\bws\s+['"][^'"]+['"]\s*,\s*([A-Za-z_]\w*(?:::[A-Za-z_]\w*)*)(?:\s*,\s*as:\s*:(\w+))?/)
        {match[1], match[2]? || "on_message"}
      end
    end

    private def controller_action_key(controller : String, action : String) : String
      "#{controller}##{action}"
    end

    def line_to_param(content : String) : Param
      # Grip context parameter parsing. Most lines never touch
      # `context.fetch_*`; bail before the six includes? probes.
      return Param.new("", "", "") unless content.includes?("context.fetch_")

      if crystal_code_marker?(content, "context.fetch_path_params[")
        # Extract parameter name from context.fetch_path_params["param_name"]
        if match = content.match(/context\.fetch_path_params\["(.+?)"\]/)
          param_name = match[1]
          return Param.new(param_name, "", "path")
        end
      end

      if crystal_code_marker?(content, "context.fetch_query_params[")
        if match = content.match(/context\.fetch_query_params\["(.+?)"\]/)
          param_name = match[1]
          return Param.new(param_name, "", "query")
        end
      end

      if crystal_code_marker?(content, "context.fetch_form_params[")
        if match = content.match(/context\.fetch_form_params\["(.+?)"\]/)
          param_name = match[1]
          return Param.new(param_name, "", "form")
        end
      end

      if crystal_code_marker?(content, "context.fetch_json_params[")
        if match = content.match(/context\.fetch_json_params\["(.+?)"\]/)
          param_name = match[1]
          return Param.new(param_name, "", "json")
        end
      end

      if crystal_code_marker?(content, "context.fetch_headers[")
        if match = content.match(/context\.fetch_headers\["(.+?)"\]/)
          param_name = match[1]
          return Param.new(param_name, "", "header")
        end
      end

      if crystal_code_marker?(content, "context.fetch_cookies[")
        if match = content.match(/context\.fetch_cookies\["(.+?)"\]/)
          param_name = match[1]
          return Param.new(param_name, "", "cookie")
        end
      end

      Param.new("", "", "")
    end

    def line_to_endpoint(content : String, scopes : Array(String)) : Endpoint
      # Quote gate first — no string literal means no route path.
      return Endpoint.new("", "") unless content.includes?('"') || content.includes?("'")

      scope_prefix = scopes.reduce("") { |prefix, scope| Noir::URLPath.join(prefix, scope) }

      # Match HTTP method calls: get "/path", Controller
      content.scan(GRIP_ROUTE_RE) do |match|
        next unless crystal_code_position?(content, match.begin(1))

        path = normalize_crystal_interpolation(match[2])
        next unless valid_crystal_route_path?(path)

        full_path = Noir::URLPath.join(scope_prefix, path)
        next unless valid_crystal_route_path?(full_path)

        return Endpoint.new(full_path, match[1].upcase)
      end

      Endpoint.new("", "")
    end

    def line_to_websocket(content : String, scopes : Array(String)) : Endpoint
      return Endpoint.new("", "") unless content.includes?("ws") && (content.includes?('"') || content.includes?("'"))

      scope_prefix = scopes.reduce("") { |prefix, scope| Noir::URLPath.join(prefix, scope) }

      content.scan(WS_ROUTE_RE) do |match|
        next unless crystal_code_position?(content, match.begin(0))

        path = normalize_crystal_interpolation(match[1])
        next unless valid_crystal_route_path?(path)

        full_path = Noir::URLPath.join(scope_prefix, path)
        next unless valid_crystal_route_path?(full_path)

        endpoint = Endpoint.new(full_path, "GET")
        endpoint.protocol = "ws"
        return endpoint
      end

      Endpoint.new("", "")
    end
  end
end
