require "../../engines/elixir_engine"
require "../../../utils/url_path"
require "../../../utils/top_level_split"
require "../../../utils/call_fold"
require "../../../utils/http_symbols"
require "../../../miniparsers/elixir_comprehension_unroller"

module Analyzer::Elixir
  class Phoenix < ElixirEngine
    analyzer_for "elixir_phoenix"

    alias ScopeEntry = NamedTuple(prefix: String, module_prefix: String, indent: Int32)
    # Route-map keys carry the configured base so multi-base (monorepo)
    # scans keep each service's controller/action mapping isolated.
    alias RouteMapKey = Tuple(String, String)

    # Store mapping of route -> controller/action for parameter extraction
    @route_map : Hash(RouteMapKey, ControllerAction) = Hash(RouteMapKey, ControllerAction).new
    @route_macros : Hash(String, RouteMacro) = Hash(String, RouteMacro).new
    @ambiguous_route_macro_names = Set(String).new
    @route_macro_names = Set(String).new
    @route_using_modules = Set(String).new
    # Plug.Router modules a `forward` can mount; the Plug analyzer emits
    # their routes under the forward path, so the forward is not a route.
    @plug_routers = {} of String => String
    # Reverse index built once after route discovery:
    #   base -> normalized controller key -> action -> indices into `@result`
    # Replaces the previous per-controller O(|routes|) scan of `@result`.
    # Indices, not copies: `Endpoint` is a struct, and the param pass writes
    # the resolved handler back into `@result`.
    @controller_endpoint_index = Hash(String, Hash(String, Hash(String, Array(Int32)))).new
    @bases_with_fq_controller_keys = Set(String).new

    # `get`/`post`/… → its precompiled route regex. `add_standard_route` runs
    # once per verb per line of every `.ex` file; `Regex.new` there recompiled
    # the same 7 PCRE2 patterns on every call (~3.4M recompiles on a 2400-file
    # repo, the dominant scan cost). The pattern depends only on the fixed verb
    # set, so build it once. See `add_standard_route` for the shape rationale.
    # RFC 10008's `query` is deliberately absent here. Unlike Plug (which
    # already ships `query/2`), Phoenix's own router macro is still pending
    # (phoenixframework/phoenix#6737); adding a bare verb here — via
    # `add_standard_route`, which has no `plug_route_path?`-style leading-`/`
    # guard — would misread any unrelated `query("literal", CapitalizedMod)`
    # local function (a common Ecto/dispatch-helper shape) as a route. Since
    # a Phoenix router sits on Plug, `match :query, ...` already routes today
    # without needing this table — see `match_route_methods` below, which
    # upcases whatever verb atom it's given.
    STANDARD_ROUTE_METHODS = {
      "get"     => "GET",
      "post"    => "POST",
      "patch"   => "PATCH",
      "put"     => "PUT",
      "delete"  => "DELETE",
      "options" => "OPTIONS",
      "head"    => "HEAD",
    }
    STANDARD_ROUTE_PATTERNS = STANDARD_ROUTE_METHODS.keys.to_h do |verb|
      {verb, Regex.new("(?:^|[^.\\w])#{verb}\\s*(?:\\(\\s*)?['\"]([^'\"]+)['\"]\\s*,\\s*([A-Z]\\w*(?:\\.[A-Za-z_]\\w*)*|unquote\\(\\s*\\w+\\s*\\))(?=\\s*[,)]|\\s*$)(?:\\s*,\\s*:(\\w+[!?]?))?")}
    end

    # File-level gate for the route-extraction pass. Controllers, schemas,
    # views, and most application modules never declare Phoenix routes, but
    # `analyze_file` used to line-scan every `.ex` file anyway. Match the
    # DSL shape (verb + optional paren + string/`unquote`/atom) so common
    # non-route uses like `Map.get(` or `forget` do not force a full scan.
    # Custom route macros collected in the first pass are checked by name
    # separately in `may_contain_phoenix_routes?`.
    PHOENIX_ROUTE_EVIDENCE_RE = /
      \b(?:get|post|put|patch|delete|options|head|match|resources?|scope|socket|live|live_dashboard|forward)
      \s*(?:\(\s*)?(?:["']|unquote\b|:)
      |\bdefmacro\s+
    /x
    ROUTE_MACRO_NAME_RE = /[A-Za-z_]\w*[!?]?/
    ROUTE_MACRO_USE_RE  = /\buse\s+([A-Z]\w*(?:\.[A-Z]\w*)*)/

    # Phoenix's own router DSL. A bare call to one of these is the built-in
    # macro, even when some other module in the tree defines a `defmacro`
    # of the same name (Plug.Router's `get`, an in-app mini router): only
    # the router module's own macro (`current_module` lookup) or an explicit
    # `Mod.get(...)` may override it.
    ROUTER_DSL_NAMES = STANDARD_ROUTE_METHODS.keys.to_set + Set{
      "match", "resource", "resources", "scope", "socket", "live", "live_dashboard",
      "forward", "pipe_through", "pipeline", "plug",
    }

    struct ControllerAction
      property controller : String
      property action : String

      def initialize(@controller : String, @action : String)
      end
    end

    struct RouteMacro
      property name : String
      property module_name : String?
      property param_names : Array(String)
      property default_bindings : Hash(String, String)
      property body_lines : Array(String)

      def initialize(@name : String,
                     @module_name : String?,
                     @param_names : Array(String),
                     @default_bindings : Hash(String, String),
                     @body_lines : Array(String))
      end
    end

    struct RouteMacroInvocation
      property route_macro : RouteMacro
      property positional_args : Array(String)
      property keyword_args : Hash(String, String)

      def initialize(@route_macro : RouteMacro,
                     @positional_args : Array(String),
                     @keyword_args : Hash(String, String))
      end
    end

    def analyze
      collect_route_macros
      @plug_routers = plug_router_modules

      # First pass: collect routes via the engine's parallel file scan.
      super

      # Build the controller→action reverse index once so the param pass
      # is O(|controllers| + |routes|) rather than O(|controllers|·|routes|).
      build_controller_endpoint_index

      # Second pass: extract parameters from controller files
      extract_controller_params

      @result
    end

    # Phoenix routers and controllers are always `.ex` modules. `.exs`
    # scripts never register routes, so skip the extension the engine
    # includes for Plug.
    protected def elixir_source_files : Array(String)
      get_files_by_extension(".ex")
    end

    def analyze_file(path : String) : Array(Endpoint)
      return [] of Endpoint unless File.extname(path) == ".ex"

      base = configured_base_for(path)
      endpoints = [] of Endpoint
      scope_stack = [] of ScopeEntry
      string_bindings = Hash(String, String).new
      in_triple_double = false
      in_triple_single = false

      # `read_file_content` reuses the detector's already-cached bytes
      # (same "utf-8"/`invalid: :skip` decoding as the `File.open` this
      # replaced) instead of re-reading the file from disk here.
      content = read_file_content(path)
      # Controllers/schemas/views dominate a Phoenix tree and never carry
      # route macros. Skip the per-line walk when nothing in the file can
      # produce an endpoint (evidence regex + known custom macro names).
      router_loops = router_loops?(content)
      return endpoints unless router_loops || may_contain_phoenix_routes?(content)
      lines = content.lines
      # A literal-table `for` / `Enum.each` in a router is read as one copy
      # of its body per row, each line keeping its source line index.
      unrolled = router_loops ? Noir::ElixirComprehensionUnroller.unroll(lines) : nil
      lines = unrolled.map(&.[0]) if unrolled
      current_module = extract_module_name(content)

      index = 0
      inline_scope_open = false
      while index < lines.size
        if inline_scope_open
          scope_stack.pop
          inline_scope_open = false
        end
        line = lines[index]

        if line.includes?("\"\"\"")
          line.scan("\"\"\"") { in_triple_double = !in_triple_double }
          index += 1
          next
        end
        if line.includes?("'''")
          line.scan("'''") { in_triple_single = !in_triple_single }
          index += 1
          next
        end
        if in_triple_double || in_triple_single
          index += 1
          next
        end

        stripped = line.strip
        if stripped.starts_with?("#")
          index += 1
          next
        end

        if stripped.starts_with?("defmacro ")
          macro_end = find_function_end(lines, index)
          index = macro_end == -1 ? index + 1 : macro_end + 1
          next
        end

        # Bindings only change on assignments / `\\` defaults — skip the
        # multi-regex update on every other line of a large router.
        if line.includes?('=') || line.includes?("\\\\") || line.lstrip.starts_with?("@")
          update_elixir_string_bindings(string_bindings, line)
        end

        if !scope_stack.empty?
          if end_match = line.match(/^(\s*)end\b/)
            end_indent = end_match[1].size
            if end_indent == scope_stack.last[:indent]
              scope_stack.pop
              index += 1
              next
            end
          end
        end

        # Scope openers always contain the `scope` token.
        opener_line, opener_lines = scope_statement(lines, index)
        opener = scope_opener(opener_line)
        if opener.nil? && (variable_scope = variable_scope_opener(opener_line))
          scope_stack << variable_scope if variable_scope[:indent] >= 0
          index += opener_lines
          next
        end
        if opener
          prefix = opener[:unquote] ? (string_bindings[opener[:value]]? || "") : opener[:value]
          scope_stack << {prefix: prefix, module_prefix: opener[:module_prefix], indent: opener[:indent]}
          if body = opener[:inline_body]
            # Popped at the top of the next iteration (see `scope_opener`).
            inline_scope_open = true
            line = body
            index += opener_lines - 1
          else
            index += opener_lines
            next
          end
        end

        if unknown_scope?(scope_stack)
          index += 1
          next
        end
        scope_prefix = current_scope_prefix(scope_stack)
        scope_module = current_scope_module(scope_stack)
        line_number = (unrolled ? unrolled[index][1] : index) + 1

        if invocation = route_macro_invocation(line, current_module)
          expanded = endpoints_from_route_macro(invocation, path, line_number, scope_prefix, scope_module)
          expanded.each do |endpoint|
            next if endpoint.method.empty?
            endpoints << endpoint
          end
          index += 1
          next
        end

        # Singular and plural resource macros can span several lines (options such as
        # `only:`/`except:` are often wrapped onto continuation lines)
        # and can open a `do` block that nests child resources under a
        # `/:parent_id` member segment. Both need the whole logical
        # statement, so assemble it before extracting routes.
        if line.includes?("resource") && line.matches?(/(?:^|[^.\w])resources?\s*(?:\(\s*)?["']/)
          statement, consumed = assemble_statement(lines, index)
          res_endpoints, nested_prefix = resources_from_statement(statement, scope_prefix, scope_module, base, string_bindings)
          res_endpoints.each do |endpoint|
            next if endpoint.method.empty?
            endpoint.details = Details.new(PathInfo.new(path, line_number))
            endpoints << endpoint
          end
          if nested_prefix
            indent = line.size - line.lstrip.size
            scope_stack << {prefix: nested_prefix, module_prefix: "", indent: indent}
          end
          index += consumed
          next
        end

        # A trailing comment (`get "/s", C, :s # get "/old", ...`) is not a route.
        found = line_to_endpoint(strip_trailing_comment(line), path, scope_prefix, scope_module, base, string_bindings)
        consumed = 1
        # `get "/page", # note` + newline + `PageController, :home`: a verb
        # route wrapped after a comma reads as nothing on its first line.
        if found.empty? && line == lines[index] && statement_open?(line)
          statement, wrapped = assemble_statement(lines, index)
          found = line_to_endpoint(statement, path, scope_prefix, scope_module, base, string_bindings)
          consumed = wrapped unless found.empty?
        end
        found.each do |endpoint|
          next if endpoint.method.empty?
          endpoint.details = Details.new(PathInfo.new(path, line_number))
          endpoints << endpoint
        end
        index += consumed
      end
      # Every route of the file, scope-joined, passes here once.
      endpoints.each { |endpoint| add_plug_path_params(endpoint) }
      endpoints
    end

    # Join the line at `start` with any continuation lines so a route
    # macro split across several physical lines is parsed as one. A
    # statement is still "open" while its last meaningful character is a
    # comma or it has more open brackets than closing ones — the shape
    # Elixir uses to wrap keyword options. Returns the assembled
    # single-line statement and how many physical lines it consumed.
    private def assemble_statement(lines : Array(String), start : Int32) : Tuple(String, Int32)
      buffer = strip_trailing_comment(lines[start]).rstrip
      consumed = 1
      while statement_open?(buffer) && (start + consumed) < lines.size
        nxt = strip_trailing_comment(lines[start + consumed]).strip
        buffer = "#{buffer} #{nxt}".rstrip
        consumed += 1
        break if consumed > 12 # safety bound: route options never wrap this far
      end
      {buffer, consumed}
    end

    # The `scope` opener starting at `start`, joined across lines when it
    # wraps after a comma (`scope "/api", # v1` + newline + `AppWeb do`),
    # so the module alias on a continuation line still scopes the routes.
    # Returns the statement and how many physical lines it spans.
    private def scope_statement(lines : Array(String), start : Int32) : Tuple(String, Int32)
      line = lines[start]
      return {line, 1} unless line.includes?("scope") && statement_open?(line)
      assemble_statement(lines, start)
    end

    private def update_elixir_string_bindings(bindings : Hash(String, String), line : String) : Nil
      update_elixir_string_bindings(bindings, line, Hash(String, String).new)
    end

    private def update_elixir_string_bindings(bindings : Hash(String, String),
                                              line : String,
                                              keyword_overrides : Hash(String, String)) : Nil
      # Callers already cheap-gate on `=` / `\\`; still bail when the
      # stripped line has neither so nested macro expansion stays cheap.
      return unless line.includes?('=') || line.includes?("\\\\") || line.lstrip.starts_with?("@")

      code = strip_trailing_comment(line).strip
      return if code.empty?

      if match = code.match(/^@([A-Za-z_]\w*)\s+(.+)$/)
        if value = literal_string_expression(match[2])
          bindings["@#{match[1]}"] = value
        end
      elsif code.includes?("Keyword.get")
        if match = code.match(/^(\w+)\s*=\s*Keyword\.get\([^,]+,\s*:\w+\s*,\s*["']([^"']+)["']\s*\)/)
          key = code.match(/Keyword\.get\([^,]+,\s*:(\w+)/).try(&.[1])
          bindings[match[1]] = key.try { |name| keyword_overrides[name]? } || match[2]
        elsif match = code.match(/^(\w+)\s*=\s*Keyword\.get\([^,]+,\s*:\w+\s*,\s*([A-Z]\w*(?:\.[A-Z]\w*)*)\s*\)/)
          key = code.match(/Keyword\.get\([^,]+,\s*:(\w+)/).try(&.[1])
          bindings[match[1]] = key.try { |name| keyword_overrides[name]? } || match[2]
        end
      elsif match = code.match(/^(\w+)\s*=\s*(.+)$/)
        if value = literal_string_expression(match[2])
          bindings[match[1]] = value
        end
      end

      if code.includes?("\\\\")
        code.scan(/(\w+)\s*\\\\\s*([A-Z]\w*(?:\.[A-Z]\w*)*)/) do |default_match|
          bindings[default_match[1]] = default_match[2]
        end
      end
    end

    # Resolve only a complete concatenation of quoted literals. Returning
    # nil for expressions containing variables avoids treating the first
    # literal fragment as the whole route prefix.
    private def literal_string_expression(expression : String) : String?
      parts = expression.split("<>")
      return if parts.empty?

      value = String::Builder.new
      parts.each do |part|
        match = part.strip.match(/^["']([^"']*)["']$/)
        return unless match
        value << match[1]
      end
      value.to_s
    end

    private def statement_open?(buffer : String) : Bool
      # Judge continuation on a string-blanked copy so brackets/commas
      # inside a literal path (`resources "/a[b", Ctrl`) don't read as an
      # unbalanced, still-open statement.
      trimmed = Noir::ElixirCalleeExtractor.strip_comment(buffer).rstrip
      return false if trimmed.empty?
      return true if trimmed.ends_with?(",")
      opens = trimmed.count('[') + trimmed.count('(') + trimmed.count('{')
      closes = trimmed.count(']') + trimmed.count(')') + trimmed.count('}')
      opens > closes
    end

    def extract_controller_params
      # Find all controller files and extract parameters. Pulls from the
      # detector-built file_map so subtree pruning and --exclude-path
      # apply to this pass too. Files are already registered in
      # CodeLocator; skip the redundant `File.exists?` syscall.
      controller_files = get_files_by_extension(".ex").select do |path|
        next false if elixir_test_path?(path)
        base_paths.any? { |base| path_under_root?(path, base) }
      end

      controller_files.each do |controller_path|
        # A route names its plug by module, not by file: a controller need
        # not live in a `*_controller.ex` file (`Controllers.Goals` in
        # `controllers/goals.ex`). Any other file is read as a controller
        # only when its module is the fully-qualified one a route names.
        conventional = controller_path.ends_with?("_controller.ex")
        next unless conventional || fq_controller_file?(controller_path)

        content = read_file_content(controller_path)
        # Action heads always bind `conn` (see the signature matcher
        # below). Controllers that never mention it cannot contribute
        # params, callees, or code-path attachments — skip them.
        next unless content.includes?("conn")

        controller_name = File.basename(controller_path, ".ex")
        controller_module = extract_controller_module(content) || controller_name

        # Extract parameters from each action in the controller
        extract_params_from_controller(content, controller_module, controller_path, fq_only: !conventional)
      rescue e
        logger.debug "Error reading controller file #{controller_path}: #{e}"
      end
    end

    # Walk `@result` + `@route_map` once and group endpoints under the
    # normalized controller key they can be matched by. The match rule is
    # asymmetric: a short mapped name (`UserController`) matches any
    # controller whose last segment equals it, so it indexes under that one
    # segment and an FQ lookup (`MyAppWeb.UserController`) still finds it;
    # an FQ mapped name matches only on full normalized equality, so it
    # indexes under the full normalized form alone.
    private def build_controller_endpoint_index : Nil
      @controller_endpoint_index.clear
      @bases_with_fq_controller_keys.clear

      @result.each_with_index do |endpoint, result_index|
        route_key = endpoint_route_map_key(endpoint)
        next unless mapping = @route_map[route_key]?

        base = route_key[0]
        action = mapping.action
        mapped = mapping.controller
        norm = normalize_controller_ref(mapped)
        @bases_with_fq_controller_keys << base if norm.includes?('.')

        by_base = @controller_endpoint_index[base] ||=
          Hash(String, Hash(String, Array(Int32))).new
        by_controller = by_base[norm] ||=
          Hash(String, Array(Int32)).new { |h, k| h[k] = [] of Int32 }
        by_controller[action] << result_index

        # Short mappings are already a single segment after normalize.
        # Nothing further to index. FQ mappings stay under the full key
        # only — they match on full equality alone.
      end
    end

    # True when this source can contribute routes in the second pass.
    # Combines the fixed DSL evidence regex with names of custom route
    # macros discovered in `collect_route_macros`, including `use Mod`
    # expansion sites for `defmacro __using__`.
    private def may_contain_phoenix_routes?(content : String) : Bool
      return true if content.matches?(PHOENIX_ROUTE_EVIDENCE_RE)

      content.scan(ROUTE_MACRO_NAME_RE) do |match|
        return true if @route_macro_names.includes?(match[0])
      end
      content.scan(ROUTE_MACRO_USE_RE) do |match|
        return true if @route_using_modules.includes?(match[1])
      end

      false
    end

    # True when a non-`*_controller.ex` file's module is a controller some
    # route names by its full module path. The module test runs on the
    # cached content only after the cheap index lookup says the base has
    # fully-qualified controller keys at all.
    private def fq_controller_file?(path : String) : Bool
      base = configured_base_for(path)
      return false unless @bases_with_fq_controller_keys.includes?(base)
      return false unless by_base = @controller_endpoint_index[base]?
      return false unless mod = extract_module_name(read_file_content(path))
      by_base.has_key?(normalize_controller_ref(mod))
    end

    def extract_params_from_controller(content : String, controller_name : String, controller_path : String, fq_only : Bool = false)
      lines = content.lines
      include_callee = callees_needed?
      endpoints_by_action = endpoints_for_controller(controller_name, controller_path, fq_only)
      return if endpoints_by_action.empty?
      spec_params = open_api_spex_params(lines)
      defp_blocks = private_function_blocks(lines)

      index = 0
      while index < lines.size
        line = lines[index]

        # `def`/`defp` is a rare token relative to body lines. Cheap
        # substring gate before the two regexes.
        unless line.includes?("def")
          index += 1
          next
        end

        if line.matches?(/^\s*defp\s/) || !(name_match = line.match(/^\s*def\s+(\w+)\(/))
          index += 1
          next
        end
        action_name = name_match[1]

        matching_endpoints = endpoints_by_action[action_name]?
        if matching_endpoints.nil? || matching_endpoints.empty?
          index += 1
          next
        end

        # A controller action's first argument is always the connection,
        # but the head can pattern-match it (`def edit(conn = %{assigns:
        # …}, _params)`, `def show(%Plug.Conn{} = conn, params)`) and a
        # long head can wrap the args across several lines
        # (`def update(\n  conn,\n  params\n) do`). Assemble the whole
        # head so the block body is located correctly, then confirm the
        # first argument really binds `conn` before treating it as an
        # action.
        signature, body_start = assemble_def_signature(lines, index)
        unless conn_first_arg?(signature)
          index += 1
          next
        end

        # Find the end of the function block once per controller action.
        block_end = find_function_end(lines, body_start)
        if block_end == -1
          index += 1
          next
        end

        callees = include_callee ? callees_from_function_block(lines, body_start, block_end, controller_path) : nil

        # `conn.params` type depends on the HTTP method (query vs form).
        # Cache the extraction per distinct method so a multi-verb action
        # (resources `update` → PUT+PATCH) only walks the body once per
        # type, not once per endpoint.
        params_by_method = {} of String => Array(Param)
        param_keys = action_param_keys(signature, lines, body_start, block_end)

        matching_endpoints.each do |result_index|
          endpoint = @result[result_index]
          append_code_path(endpoint.details, PathInfo.new(controller_path, index + 1))
          # The first clause of a multi-clause action is its definition site.
          endpoint.handler ||= Handler.new("#{controller_name}.#{action_name}", controller_path, index + 1)

          params = params_by_method[endpoint.method] ||= begin
            found = extract_params_from_function_block(lines, body_start, block_end, endpoint.method)
            # A private helper the action hands `conn` to reads the same
            # request (`star_path = parse_star_path(conn)`). One level deep.
            local_helpers_called(lines, body_start, block_end, defp_blocks).each do |(h_start, h_end)|
              found.concat(extract_params_from_function_block(lines, h_start, h_end, endpoint.method))
            end
            found
          end
          params.each { |param| endpoint.push_param(param) }
          spec_params[action_name]?.try &.each { |param| endpoint.push_param(param) }
          unless param_keys.empty?
            path_names = endpoint.url.scan(/[:*](\w+)/).map(&.[1]).to_set
            param_type = endpoint.method == "GET" ? "query" : "form"
            param_keys.each do |key|
              endpoint.push_param(Param.new(key, "", param_type)) unless path_names.includes?(key)
            end
          end

          attach_elixir_callees(endpoint, callees) if callees
          @result[result_index] = endpoint
        end

        index += 1
      end
    end

    # `defp name ... do ... end` blocks of a controller, by name, as
    # `{body_start, block_end}` line spans. The `, do:` one-liner form has no
    # block to read and is skipped.
    private def private_function_blocks(lines : Array(String)) : Hash(String, Array(Tuple(Int32, Int32)))
      blocks = Hash(String, Array(Tuple(Int32, Int32))).new
      lines.each_with_index do |line, index|
        next unless line.includes?("defp") && (m = line.match(/^\s*defp\s+(\w+[!?]?)\(/))
        _, body_start = assemble_def_signature(lines, index)
        next unless Noir::ElixirCalleeExtractor.strip_comment(lines[body_start]).rstrip.ends_with?("do")
        block_end = find_function_end(lines, body_start)
        next if block_end == -1
        (blocks[m[1]] ||= [] of Tuple(Int32, Int32)) << {body_start, block_end}
      end
      blocks
    end

    # The private helpers an action body passes `conn` to
    # (`helper(conn, ...)` or `conn |> helper(...)`).
    private def local_helpers_called(lines : Array(String), body_start : Int32, block_end : Int32,
                                     blocks : Hash(String, Array(Tuple(Int32, Int32)))) : Array(Tuple(Int32, Int32))
      return [] of Tuple(Int32, Int32) if blocks.empty?
      names = Set(String).new
      lines[(body_start + 1)...block_end].each do |line|
        next unless line.includes?("conn")
        line.scan(/(?<![\w.:])(\w+[!?]?)\(\s*conn\b|\bconn\s*\|>\s*(\w+[!?]?)\(/) do |m|
          name = m[1]? || m[2]
          names << name if blocks.has_key?(name)
        end
      end
      names.flat_map { |name| blocks[name] }
    end

    # OpenApiSpex declares an action's inputs next to it:
    # `operation(:index, parameters: [limit: [in: :query, ...]])` or
    # `parameters: [Operation.parameter(:id, :path, :integer, "…")]`.
    # Returns action name -> declared query/path/header/cookie params.
    private def open_api_spex_params(lines : Array(String)) : Hash(String, Array(Param))
      found = Hash(String, Array(Param)).new
      lines.each_with_index do |line, index|
        next unless line.includes?("operation") && (m = line.match(/^\s*operation\s*\(?\s*:(\w+[!?]?)\s*,/))
        buffer = String::Builder.new
        depth = 0
        lines[index, 80].each do |part|
          code = Noir::ElixirCalleeExtractor.strip_comment(part)
          buffer << code << ' '
          depth += code.count("([{") - code.count(")]}")
          break if depth <= 0
        end
        statement = buffer.to_s
        next unless (at = statement.index(/\bparameters:\s*\[/)) && (list = enclosed_span(statement[at..], '[', ']'))
        params = [] of Param
        split_top_level_commas(list).each do |entry|
          if kw = entry.match(/\A\s*(\w+):\s*\[.*?\bin:\s*:(query|path|header|cookie)\b/m)
            params << Param.new(kw[1], "", kw[2])
          elsif call = entry.match(/\bparameter\(\s*:(\w+)\s*,\s*:(query|path|header|cookie)\b/)
            params << Param.new(call[1], "", call[2])
          end
        end
        found[m[1]] = params unless params.empty?
      end
      found
    end

    # The head's first argument binds the connection: `conn`, `_conn`, or a
    # pattern bound to it (`%Plug.Conn{assigns: %{site: site}} = conn`,
    # whose commas a flat match cannot see past).
    private def conn_first_arg?(signature : String) : Bool
      return false unless args = enclosed_span(signature, '(', ')')
      return false unless first = split_top_level_commas(args)[0]?
      first.matches?(/\A\s*_?conn\b|\A\s*%[^{]*\{.*\bconn\s*\z/m)
    end

    # String keys an action reads from its params map: the top-level keys of
    # a `%{"user" => user_params}` head pattern, and `params["q"]` /
    # `Map.get(params, "page")` reads of the variable bound to the map.
    private def action_param_keys(signature : String, lines : Array(String), body_start : Int32, block_end : Int32) : Array(String)
      keys = [] of String
      return keys unless args = enclosed_span(signature, '(', ')')
      return keys unless pattern = split_top_level_commas(args)[1]?
      pattern = pattern.strip

      if (map_open = pattern.index("%{")) && (inner = enclosed_span(pattern[(map_open + 1)..], '{', '}'))
        split_top_level_commas(inner).each do |entry|
          if key = entry.match(/\A\s*"([^"]+)"\s*=>/)
            keys << key[1]
          end
        end
      end

      # `params`, `%{...} = params` or `params = %{...}` binds the whole map.
      if bound = pattern.match(/(?:\A|[^=]=)\s*([a-z]\w*)\s*\z/) || pattern.match(/\A([a-z]\w*)\s*=[^>]/)
        var = bound[1]
        read_re = /(?<![\w.])#{Regex.escape(var)}\[\s*"([^"]+)"\s*\]|Map\.(?:get|fetch!?)\(\s*#{Regex.escape(var)}\s*,\s*"([^"]+)"/
        lines[(body_start + 1)...block_end].each do |line|
          next unless line.includes?(var)
          strip_trailing_comment(line).scan(read_re) { |m| keys << (m[1]? || m[2]) }
        end
      end

      keys.uniq
    end

    # The text inside the first `open`...`close` pair of `text`, nesting
    # counted (string contents are not special-cased).
    private def enclosed_span(text : String, open : Char, close : Char) : String?
      return unless start = text.index(open)
      depth = 0
      text.each_char_with_index do |char, i|
        next if i < start
        depth += 1 if char == open
        depth -= 1 if char == close
        return text[(start + 1)...i] if depth == 0
      end
    end

    # Join a `def` head that may span several physical lines and return
    # `{assembled_head, body_start}` where `body_start` is the line that
    # opens the block (`) do` / `do`). Tracks parenthesis depth so the
    # arg list is closed before the block-opening `do` is recognised
    # (and the inline `do:` keyword form is ignored). Falls back to the
    # definition line itself if no block opener turns up within a small
    # bound.
    private def assemble_def_signature(lines : Array(String), start : Int32) : Tuple(String, Int32)
      buffer = ""
      paren = 0
      i = start
      limit = Math.min(lines.size, start + 16)
      while i < limit
        text = strip_trailing_comment(lines[i])
        buffer = buffer.empty? ? text.strip : "#{buffer} #{text.strip}"
        # Count parens and look for the block `do` on a string-blanked
        # copy so a paren or the word `do` inside a default value
        # (`def f(x \\ "(")`, `def f(mode \\ :do)`) doesn't skew the
        # depth or fire early.
        code = Noir::ElixirCalleeExtractor.strip_comment(text)
        paren += code.count('(') - code.count(')')
        # The block opens at the first top-level `do` once the argument
        # list's parentheses are balanced; the paren guard keeps a `do`
        # buried in a default value or atom inside the args from firing.
        if paren <= 0 && code.includes?("do") && code.matches?(/\bdo\b(?!:)/)
          return {buffer, i}
        end
        i += 1
      end
      {buffer, start}
    end

    private def collect_route_macros : Nil
      @route_macros.clear
      @ambiguous_route_macro_names.clear

      files = get_files_by_extension(".ex").reject { |path| elixir_test_path?(path) }

      # Macro bodies are independent per file, but the merge is last-wins on
      # the bare macro name, so it runs in file order rather than in
      # worker-completion order (see `Analyzer#ordered_scan_files`).
      # Parallelism matters on large Phoenix trees where most files are
      # rejected by the `defmacro` substring gate after a single read.
      per_file = ordered_parallel_analyze(files) do |path|
        content = read_file_content(path)
        # Vast majority of `.ex` files never define macros. Cheap
        # substring gate before line-splitting and signature assembly.
        next unless content.includes?("defmacro")

        lines = content.lines
        module_stack = [] of Tuple(String, Int32)
        depth = 0
        in_triple_double = false
        in_triple_single = false
        local = [] of Tuple(String, RouteMacro)

        index = 0
        while index < lines.size
          line = lines[index]

          if line.includes?("\"\"\"")
            line.scan("\"\"\"") { in_triple_double = !in_triple_double }
            index += 1
            next
          end
          if line.includes?("'''")
            line.scan("'''") { in_triple_single = !in_triple_single }
            index += 1
            next
          end
          if in_triple_double || in_triple_single
            index += 1
            next
          end

          if module_match = line.match(/^\s*defmodule\s+([A-Z]\w*(?:\.[A-Z]\w*)*)\s+do\b/)
            depth += elixir_block_depth_delta(line)
            module_stack << {module_match[1], depth}
            index += 1
            next
          end
          stripped = line.strip

          unless stripped.starts_with?("defmacro ")
            depth += elixir_block_depth_delta(line)
            while (mod = module_stack.last?) && depth < mod[1]
              module_stack.pop
            end
            index += 1
            next
          end

          signature, body_start = assemble_def_signature(lines, index)
          name = signature.match(/\bdefmacro\s+(\w+[!?]?)/).try(&.[1])
          macro_end = find_function_end(lines, body_start)
          if name.nil? || macro_end == -1
            index += 1
            next
          end

          body_lines = lines[(body_start + 1)...macro_end] || [] of String
          default_bindings = Hash(String, String).new
          update_elixir_string_bindings(default_bindings, signature)
          body_lines.each { |body_line| update_elixir_string_bindings(default_bindings, body_line) }
          module_name = module_stack.last?.try(&.[0])
          route_macro = RouteMacro.new(
            name,
            module_name,
            parse_macro_param_names(signature),
            default_bindings,
            body_lines
          )

          local << {name, route_macro}
          local << {"#{module_name}.#{name}", route_macro} if module_name

          (index..macro_end).each { |line_index| depth += elixir_block_depth_delta(lines[line_index]) }
          index = macro_end + 1
          while (mod = module_stack.last?) && depth < mod[1]
            module_stack.pop
          end
        end

        local.empty? ? nil : local
      rescue e
        logger.debug "Error collecting Phoenix route macros from #{path}: #{e}"
        nil
      end
      per_file.each do |local|
        local.each do |key, route_macro|
          if key.includes?('.')
            @route_macros[key] = route_macro
            next
          end

          next if @ambiguous_route_macro_names.includes?(key)
          if existing = @route_macros[key]?
            if existing.module_name != route_macro.module_name
              @route_macros.delete(key)
              @ambiguous_route_macro_names << key
            else
              @route_macros[key] = route_macro
            end
          else
            @route_macros[key] = route_macro
          end
        end
      end

      @route_macro_names.clear
      @route_using_modules.clear
      @route_macros.each_key do |key|
        if key.ends_with?(".__using__")
          @route_using_modules << key[0, key.size - ".__using__".size]
        elsif !key.includes?('.')
          @route_macro_names << key
        end
      end
      @ambiguous_route_macro_names.each { |name| @route_macro_names << name }
    end

    private def parse_macro_param_names(signature : String) : Array(String)
      params = [] of String
      args = signature.match(/\bdefmacro\s+\w+[!?]?\s*\((.*)\)\s+do\b/).try(&.[1])
      return params unless args

      split_top_level_commas(args).each do |part|
        if match = part.strip.match(/^(\w+)/)
          params << match[1]
        end
      end
      params
    end

    private def route_macro_invocation(line : String, current_module : String?) : RouteMacroInvocation?
      # No macros collected → nothing to expand. Cheap reject for the
      # common case (projects without custom route macros).
      return if @route_macros.empty?

      code = strip_trailing_comment(line).strip
      return if code.empty?

      if code.starts_with?("use ")
        if use_match = code.match(/^use\s+([A-Z]\w*(?:\.[A-Z]\w*)*)(?:\s*,\s*(.*))?$/)
          route_macro = @route_macros["#{use_match[1]}.__using__"]?
          return unless route_macro

          keyword_args = parse_keyword_args(use_match[2]? || "")
          return RouteMacroInvocation.new(route_macro, [] of String, keyword_args)
        end
        return
      end

      call_match = code.match(/^(?:(?<module>[A-Z]\w*(?:\.[A-Z]\w*)*)\.)?(?<name>[a-z_]\w*[!?]?)\s*(?:\((?<args>.*)\)|(?<bare>.*))?$/)
      return unless call_match

      name = call_match["name"]
      # Most lines fail this lookup; check bare name first (O(1) hash).
      module_name = call_match["module"]?
      route_macro = if module_name
                      @route_macros["#{module_name}.#{name}"]?
                    elsif current_module && @route_macros.has_key?("#{current_module}.#{name}")
                      @route_macros["#{current_module}.#{name}"]
                    elsif !ROUTER_DSL_NAMES.includes?(name)
                      @route_macros[name]?
                    end
      return unless route_macro

      args_text = call_match["args"]? || call_match["bare"]? || ""
      positional_args, keyword_args = parse_macro_call_args(args_text)
      RouteMacroInvocation.new(route_macro, positional_args, keyword_args)
    end

    private def parse_macro_call_args(args_text : String) : Tuple(Array(String), Hash(String, String))
      positional_args = [] of String
      keyword_args = Hash(String, String).new

      split_top_level_commas(args_text).each do |part|
        stripped = part.strip
        next if stripped.empty?

        if match = stripped.match(/^(\w+):\s*(.+)$/)
          value = literal_macro_value(match[2])
          keyword_args[match[1]] = value if value
        elsif value = literal_macro_value(stripped)
          positional_args << value
        end
      end

      {positional_args, keyword_args}
    end

    private def parse_keyword_args(args_text : String) : Hash(String, String)
      _, keyword_args = parse_macro_call_args(args_text)
      keyword_args
    end

    private def literal_macro_value(value : String) : String?
      stripped = value.strip
      if match = stripped.match(/^["']([^"']+)["']$/)
        match[1]
      elsif stripped.matches?(/^[A-Z]\w*(?:\.[A-Z]\w*)*$/)
        stripped
      end
    end

    # Split an Elixir macro argument list on top-level commas.
    #
    # `Rules::SHARED_DEPTH_RAW` verbatim: one shared depth over `()`, `[]`
    # and `{}`, both quote styles, nothing stripped and every part kept —
    # `parse_macro_call_args` indexes positionally, so an interior empty
    # has to hold its slot.
    private def split_top_level_commas(text : String) : Array(String)
      Noir::TopLevelSplit.split(text, ',', Noir::TopLevelSplit::Rules::SHARED_DEPTH_RAW)
    end

    private def endpoints_from_route_macro(invocation : RouteMacroInvocation,
                                           path : String,
                                           call_line : Int32,
                                           outer_scope_prefix : String,
                                           outer_scope_module : String) : Array(Endpoint)
      route_macro = invocation.route_macro
      base = configured_base_for(path)
      bindings = route_macro.default_bindings.dup
      route_macro.param_names.each_with_index do |param_name, index|
        if value = invocation.positional_args[index]?
          bindings[param_name] = value
        end
      end

      scope_stack = [] of ScopeEntry
      endpoints = [] of Endpoint
      index = 0
      inline_scope_open = false
      body_lines = route_macro.body_lines
      if body_lines.any? { |body_line| Noir::ElixirComprehensionUnroller.loop_head?(body_line) }
        body_lines = Noir::ElixirComprehensionUnroller.unroll(body_lines).map(&.[0])
      end

      while index < body_lines.size
        if inline_scope_open
          scope_stack.pop
          inline_scope_open = false
        end
        line = strip_trailing_comment(body_lines[index])
        stripped = line.strip

        if stripped.empty? || stripped.starts_with?("#")
          index += 1
          next
        end

        if line.includes?('=') || line.includes?("\\\\") || line.lstrip.starts_with?("@")
          update_elixir_string_bindings(bindings, line, invocation.keyword_args)
        end

        if !scope_stack.empty?
          if end_match = line.match(/^(\s*)end\b/)
            end_indent = end_match[1].size
            if end_indent == scope_stack.last[:indent]
              scope_stack.pop
              index += 1
              next
            end
          end
        end

        opener_line, opener_lines = scope_statement(body_lines, index)
        opener = scope_opener(opener_line)
        if opener.nil? && (variable_scope = variable_scope_opener(opener_line))
          scope_stack << variable_scope if variable_scope[:indent] >= 0
          index += opener_lines
          next
        end
        if opener
          prefix = opener[:unquote] ? bindings[opener[:value]]? : opener[:value]
          unless prefix
            index += opener_lines
            next
          end
          scope_stack << {prefix: prefix, module_prefix: opener[:module_prefix], indent: opener[:indent]}
          if body = opener[:inline_body]
            inline_scope_open = true
            line = body
            index += opener_lines - 1
          else
            index += opener_lines
            next
          end
        end

        if unknown_scope?(scope_stack)
          index += 1
          next
        end
        scope_prefix = Noir::URLPath.join(outer_scope_prefix, current_scope_prefix(scope_stack))
        scope_module = combine_scope_modules(outer_scope_module, current_scope_module(scope_stack))

        if line.includes?("resource") && line.matches?(/(?:^|[^.\w])resources?\s*(?:\(\s*)?["']/)
          statement, consumed = assemble_statement(body_lines, index)
          res_endpoints, nested_prefix = resources_from_statement(statement, scope_prefix, scope_module, base, bindings)
          res_endpoints.each do |endpoint|
            endpoint.details = Details.new(PathInfo.new(path, call_line))
            endpoints << endpoint
          end
          if nested_prefix
            indent = line.size - line.lstrip.size
            scope_stack << {prefix: nested_prefix, module_prefix: "", indent: indent}
          end
          index += consumed
          next
        end

        line_to_endpoint(line, path, scope_prefix, scope_module, base, bindings).each do |endpoint|
          endpoint.details = Details.new(PathInfo.new(path, call_line))
          endpoints << endpoint
        end

        index += 1
      end

      endpoints
    end

    private def endpoints_for_controller(controller_name : String, controller_path : String, fq_only : Bool = false) : Hash(String, Array(Int32))
      endpoints_by_action = Hash(String, Array(Int32)).new { |hash, key| hash[key] = [] of Int32 }
      base = configured_base_for(controller_path)

      by_base = @controller_endpoint_index[base]?
      return endpoints_by_action unless by_base

      # Lookup under the full normalized name and, when it has a module
      # prefix, under the last segment so short mapped controllers
      # (`UserController`) still match an FQ module extract.
      # Index keys already encode the match rule: short mappings live under
      # a single segment, FQ mappings only under the full form.
      norm = normalize_controller_ref(controller_name)
      keys = [norm]
      if norm.includes?('.') && !fq_only
        keys << (norm.split('.').last || norm)
      end

      keys.uniq.each do |key|
        next unless by_controller = by_base[key]?
        by_controller.each do |action, indices|
          endpoints_by_action[action].concat(indices)
        end
      end

      endpoints_by_action
    end

    # Route-map key for a recorded route: the configured base plus the
    # `METHOD::path` discriminator.
    private def route_map_key(base : String, method : String, path : String) : RouteMapKey
      {base, "#{method}::#{path}"}
    end

    # Route-map key for an already-emitted endpoint, deriving its base from
    # the route file the endpoint was discovered in.
    private def endpoint_route_map_key(endpoint : Endpoint) : RouteMapKey
      route_path = endpoint.details.code_paths.first?
      base = route_path ? configured_base_for(route_path.path) : @base_path
      {base, "#{endpoint.method}::#{endpoint.url}"}
    end

    def find_function_end(lines : Array(String), start_index : Int32) : Int32
      # Find the matching "end" for the function starting with "def"
      return -1 if start_index >= lines.size

      depth = 1
      (start_index + 1...lines.size).each do |i|
        depth += elixir_block_depth_delta(lines[i].strip)
        return i if depth == 0
      end

      -1
    end

    def extract_params_from_function_block(lines : Array(String), start_index : Int32, end_index : Int32, method : String) : Array(Param)
      params = Array(Param).new
      seen_params = Set(String).new # Track seen params for O(1) lookup

      # Extract parameters from the function block content, with a wrapped
      # read (`get_req_header(` / `conn,` / `"x-key"` / `)`) folded.
      Noir::CallFold.fold(lines[start_index..end_index]) { |l| strip_trailing_comment(l) }.each do |line|
        # Most action lines are business logic with no param accessors.
        # Five PCRE scans only run when a conn accessor or header helper
        # is present.
        has_conn = line.includes?("conn.")
        has_header = line.includes?("get_req_header")
        next unless has_conn || has_header

        if has_conn
          # Extract query parameters (conn.query_params["param"])
          if line.includes?("query_params")
            line.scan(/conn\.query_params\[["']([^"']+)["']\]/) do |match|
              param_name = match[1]
              param_key = "query:#{param_name}"
              unless seen_params.includes?(param_key)
                params << Param.new(param_name, "", "query")
                seen_params << param_key
              end
            end
          end

          # Extract params (could be query for GET or form for POST/PUT/PATCH)
          if line.includes?("params[")
            line.scan(/conn\.params\[["']([^"']+)["']\]/) do |match|
              param_name = match[1]
              param_type = (method == "GET") ? "query" : "form"
              param_key = "#{param_type}:#{param_name}"
              unless seen_params.includes?(param_key)
                params << Param.new(param_name, "", param_type)
                seen_params << param_key
              end
            end
          end

          # Extract body parameters (conn.body_params["param"])
          if line.includes?("body_params")
            line.scan(/conn\.body_params\[["']([^"']+)["']\]/) do |match|
              param_name = match[1]
              param_key = "form:#{param_name}"
              unless seen_params.includes?(param_key)
                params << Param.new(param_name, "", "form")
                seen_params << param_key
              end
            end
          end

          # Extract cookie parameters (conn.cookies["cookie_name"])
          if line.includes?("cookies")
            line.scan(/conn\.cookies\[["']([^"']+)["']\]/) do |match|
              param_name = match[1]
              param_key = "cookie:#{param_name}"
              unless seen_params.includes?(param_key)
                params << Param.new(param_name, "", "cookie")
                seen_params << param_key
              end
            end
          end
        end

        # Extract header parameters (get_req_header(conn, "header-name"))
        if has_header
          line.scan(/get_req_header\(conn,\s*["']([^"']+)["']\)/) do |match|
            param_name = match[1]
            param_key = "header:#{param_name}"
            unless seen_params.includes?(param_key)
              params << Param.new(param_name, "", "header")
              seen_params << param_key
            end
          end
        end
      end

      params
    end

    private def append_code_path(details : Details, path_info : PathInfo)
      return if details.code_paths.any? { |existing| existing == path_info }
      details.add_path(path_info)
    end

    private def callees_from_function_block(lines : Array(String),
                                            start_index : Int32,
                                            end_index : Int32,
                                            controller_path : String) : Array(Noir::ElixirCalleeExtractor::Entry)
      return [] of Noir::ElixirCalleeExtractor::Entry if end_index <= start_index

      body_lines = lines[(start_index + 1)...end_index]
      return [] of Noir::ElixirCalleeExtractor::Entry if body_lines.empty?

      Noir::ElixirCalleeExtractor.callees_for_lines(body_lines, controller_path, start_index + 2)
    end

    private def extract_controller_module(content : String) : String?
      extract_module_name(content)
    end

    MODULE_NAME_RE = /^\s*defmodule\s+([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*)\s+do\b/m

    private def extract_module_name(content : String) : String?
      # Single multiline search for the first `defmodule` instead of
      # allocating an iterator over every line of large modules.
      content.match(MODULE_NAME_RE).try(&.[1])
    end

    private def normalize_controller_ref(controller : String) : String
      normalized = controller.downcase.gsub("_controller", "controller")
      normalized.ends_with?("controller") ? normalized[0, normalized.size - "controller".size] : normalized
    end

    # The optional positional alias must not be the first key of a trailing
    # keyword list (`scope "/x", as: :y do`), hence the `(?![a-z_]\w*:)`.
    SCOPE_LITERAL_RE   = /^(\s*)scope\s*(?:\(\s*)?["']([^"']+)["'](?:\s*,\s*(?![a-z_]\w*:)([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*))?/
    SCOPE_UNQUOTE_RE   = /^(\s*)scope\s*(?:\(\s*)?unquote\(\s*(\w+)\s*\)(?:\s*,\s*(?![a-z_]\w*:)([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*))?/
    SCOPE_ATTRIBUTE_RE = /^(\s*)scope\s*(?:\(\s*)?(@[A-Za-z_]\w*)(?:\s*,\s*(?![a-z_]\w*:)([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*))?/
    # `scope path: "/api", alias: App do` / `scope alias: App do`: options only.
    SCOPE_KEYWORD_RE  = /^(\s*)scope\s*(?:\(\s*)?(?=[a-z_]\w*:\s)/
    SCOPE_PATH_KW_RE  = /\bpath:\s*(?:["']([^"']*)["']|(@[A-Za-z_]\w*))/
    SCOPE_ALIAS_KW_RE = /\balias:\s*([A-Z]\w*(?:\.[A-Za-z_]\w*)*)/
    SCOPE_INLINE_RE   = /(?:^|[\s,(])do:\s*(.+)$/

    # A `scope` opener on `line`: its indent, the literal prefix (or the
    # `unquote(var)` name when `unquote` is set), the module alias, and —
    # for the one-line `scope "/admin", App, do: get(...)` form, which has
    # no `end` — the inline body. Callers push the scope, read the body
    # under it, and pop it before the next line so the prefix cannot leak.
    # The prefix and alias may also come from `path:` / `alias:` options.
    private def scope_opener(line : String) : NamedTuple(indent: Int32, value: String, unquote: Bool, module_prefix: String, inline_body: String?)?
      return unless line.includes?("scope")

      unquote = false
      match = line.match(SCOPE_LITERAL_RE)
      unless match
        match = line.match(SCOPE_UNQUOTE_RE)
        unquote = true if match
      end
      unless match
        match = line.match(SCOPE_ATTRIBUTE_RE)
        unquote = true if match
      end
      keyword_only = false
      unless match
        match = line.match(SCOPE_KEYWORD_RE)
        return unless match
        keyword_only = true
      end

      tail = strip_trailing_comment(match.post_match)
      inline = tail.match(SCOPE_INLINE_RE)
      inline_body = inline.try(&.[1])
      options = inline ? tail[0, inline.begin(0)] : tail
      path_option = options.match(SCOPE_PATH_KW_RE)
      value = if keyword_only
                if path_option
                  if attribute = path_option[2]?
                    unquote = true
                    attribute
                  else
                    path_option[1]? || ""
                  end
                else
                  ""
                end
              else
                match[2]
              end
      module_prefix = (keyword_only ? nil : match[3]?) || options.match(SCOPE_ALIAS_KW_RE).try(&.[1]) || ""
      {indent: match[1].size, value: value, unquote: unquote, module_prefix: module_prefix, inline_body: inline_body}
    end

    SCOPE_VARIABLE_RE = /^(\s*)scope(?:\s*\(\s*|\s+)(?![\["'%@:]|do\b|unquote\b)[A-Za-z_]/
    UNKNOWN_SCOPE     = "\0"

    # A `scope` block whose path is a variable or a call (`scope prefix do`,
    # `scope base_path() do`): its routes sit under a path the walk cannot
    # know, so the scope is pushed as unknown and they are skipped. Indent
    # -1 marks the one-line `do:` form, which has no `end` to pop.
    private def variable_scope_opener(line : String) : ScopeEntry?
      return unless line.includes?("scope") && (match = line.match(SCOPE_VARIABLE_RE))
      code = strip_trailing_comment(line).rstrip
      inline = code.matches?(SCOPE_INLINE_RE)
      return unless inline || code.matches?(/\bdo\z/)
      {prefix: UNKNOWN_SCOPE, module_prefix: "", indent: inline ? -1 : match[1].size}
    end

    private def unknown_scope?(scope_stack : Array(ScopeEntry)) : Bool
      scope_stack.any? { |scope| scope[:prefix] == UNKNOWN_SCOPE }
    end

    # A router that may iterate a literal table (`for ... <-`, `Enum.each`).
    private def router_loops?(content : String) : Bool
      (content.includes?("Router") || content.includes?(":router")) &&
        ((content.includes?("for ") && content.includes?("<-")) || content.includes?("Enum.each"))
    end

    private def current_scope_prefix(scope_stack : Array(ScopeEntry)) : String
      prefix = ""
      scope_stack.each do |scope|
        prefix = Noir::URLPath.join(prefix, scope[:prefix])
      end
      prefix
    end

    private def current_scope_module(scope_stack : Array(ScopeEntry)) : String
      scope_module = ""
      scope_stack.each do |scope|
        module_prefix = scope[:module_prefix]
        next if module_prefix.empty?

        if scope_module.empty? || module_prefix.starts_with?("#{scope_module}.")
          scope_module = module_prefix
        else
          scope_module = "#{scope_module}.#{module_prefix}"
        end
      end
      scope_module
    end

    private def combine_scope_modules(left : String, right : String) : String
      return right if left.empty?
      return left if right.empty?
      return right if right.starts_with?("#{left}.")
      "#{left}.#{right}"
    end

    private def scoped_route_path(scope_prefix : String, route_path : String) : String
      scope = normalize_elixir_interpolation(scope_prefix)
      route = normalize_elixir_interpolation(route_path)
      # `URLPath.join` keeps a child `/`, so `scope "/api"` + `get "/"` became
      # `/api/`. Phoenix serves that route at the scope itself. Root stays `/`.
      if route == "/" && !scope.empty?
        trimmed = scope.rstrip('/')
        return trimmed.empty? ? "/" : trimmed
      end
      Noir::URLPath.join(scope, route)
    end

    # `forward` passes every method and every subpath to the plug. `{/*path}`
    # is the optional group `CLI::Inspect` already matches as the prefix and
    # everything under it. `ANY /health` stays an exact path.
    private def forward_mount_url(path : String) : String
      prefix = path == "/" ? "" : path.rstrip('/')
      "#{prefix}{/*path}"
    end

    # Elixir double-quoted strings interpolate `#{expr}`, and the
    # Phoenix Router DSL captures the literal characters between
    # quotes. Without normalization, `get "/api/#{@version}/items"`
    # produced URL `/api/#{@version}/items` with the `#{@…}` syntax
    # leaking into the path. Rewrite each interpolation site to a
    # `{name}` placeholder (stripping any leading `@` module-
    # attribute sigil) so the path-parameter extractor recognises
    # it and the URL template reads cleanly. Mirrors the Python
    # f-string, Ruby `#{}`, PHP `$var`, and Crystal `#{}` fixes.
    ELIXIR_INTERPOLATION_RE = /\#\{([^}]+)\}/

    private def normalize_elixir_interpolation(path : String) : String
      # Most route literals have no `#{…}`; skip the PCRE gsub then.
      return path unless path.includes?("\#{")
      path.gsub(ELIXIR_INTERPOLATION_RE) do |_|
        token = $~[1].strip.lstrip('@')
        "{#{token}}"
      end
    end

    private def scoped_controller(scope_module : String, controller : String) : String
      return controller if scope_module.empty?
      return controller if controller.starts_with?("#{scope_module}.")
      "#{scope_module}.#{controller}"
    end

    private def resolve_unquoted_ref(ref : String, bindings : Hash(String, String)) : String?
      if match = ref.match(/^unquote\(\s*(\w+)\s*\)$/)
        bindings[match[1]]?
      else
        ref
      end
    end

    def line_to_endpoint(line : String,
                         file_path : String,
                         scope_prefix : String = "",
                         scope_module : String = "",
                         base : String = @base_path,
                         string_bindings : Hash(String, String) = Hash(String, String).new) : Array(Endpoint)
      endpoints = Array(Endpoint).new

      # Standard HTTP methods - extract controller and action info
      STANDARD_ROUTE_METHODS.each do |verb, http_method|
        add_standard_route(endpoints, line, verb, http_method, scope_prefix, scope_module, base, string_bindings)
      end

      # Socket / LiveView / dashboard / forward / match — each gated by a
      # cheap substring so the common `get "/…"` lines skip the rest.
      if line.includes?("socket")
        line.scan(/(?:^|[^.\w])socket\s*(?:\(\s*)?['"](.+?)['"]\s*,\s*(.+?)\s*/) do |match|
          next unless absolute_route_path?(match[1])
          tmp = Endpoint.new(scoped_route_path(scope_prefix, match[1]), "GET")
          tmp.protocol = "ws"
          endpoints << tmp
        end
      end

      if line.includes?("live")
        line.scan(/(?:^|[^.\w])live\s*(?:\(\s*)?['"](.+?)['"]\s*,\s*(.+?)\s*/) do |match|
          next unless absolute_route_path?(match[1])
          endpoints << Endpoint.new(scoped_route_path(scope_prefix, match[1]), "GET")
        end

        if line.includes?("live_dashboard")
          line.scan(/(?:^|[^.\w])live_dashboard\s*(?:\(\s*)?['"](.+?)['"]/) do |match|
            next unless absolute_route_path?(match[1])
            endpoints << Endpoint.new(scoped_route_path(scope_prefix, match[1]), "GET")
          end
        end
      end

      if line.includes?("forward")
        line.scan(/(?:^|[^.\w])forward\s*(?:\(\s*)?['"](.+?)['"](?:\s*,\s*(?:to:\s*)?([A-Z]\w*(?:\.[A-Z]\w*)*))?/) do |match|
          next unless absolute_route_path?(match[1])
          next if (target = match[2]?) && resolve_plug_router(target, scope_module, @plug_routers)
          endpoints << Endpoint.new(forward_mount_url(scoped_route_path(scope_prefix, match[1])), "ANY")
        end
      end

      if line.includes?("match")
        if via_match = line.match(/(?:^|[^.\w])match\s*(?:\(\s*)?['"]([^'"]+)['"]\s*,\s*([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*)\s*,\s*:(\w+[!?]?)[^\]]*via:\s*\[([^\]]+)\]/)
          if absolute_route_path?(via_match[1])
            path = scoped_route_path(scope_prefix, via_match[1])
            controller = scoped_controller(scope_module, via_match[2])
            controller_action = via_match[3]
            via_match[4].scan(/:(\w+)/) do |method_match|
              http_method = method_match[1].upcase
              @route_map[route_map_key(base, http_method, path)] = ControllerAction.new(controller, controller_action)
              endpoints << Endpoint.new(path, http_method)
            end
          end
        end

        if match = line.match(/(?:^|[^.\w])match\s*(?:\(\s*)?:(\w+|\*)\s*,\s*['"]([^'"]+)['"]\s*,\s*([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*|unquote\(\s*\w+\s*\))\s*,\s*:(\w+[!?]?)/)
          if absolute_route_path?(match[2])
            http_methods = match_route_methods(match[1])
            path = scoped_route_path(scope_prefix, match[2])
            controller_action = match[4]
            controller = resolve_unquoted_ref(match[3], string_bindings)
            http_methods.each do |http_method|
              @route_map[route_map_key(base, http_method, path)] = ControllerAction.new(scoped_controller(scope_module, controller), controller_action) if controller
              endpoints << Endpoint.new(path, http_method)
            end
          end
        end
      end

      endpoints
    end

    private def absolute_route_path?(path : String) : Bool
      path.starts_with?('/')
    end

    # Expand a (possibly multi-line) `resources` macro into the REST
    # routes it generates. Returns the endpoints plus, when the macro
    # opens a `do` block, the relative member prefix (`path/:singular_id`)
    # that child routes nest under — `nil` for a leaf resource.
    private def resources_from_statement(statement : String,
                                         scope_prefix : String,
                                         scope_module : String,
                                         base : String,
                                         string_bindings : Hash(String, String)) : Tuple(Array(Endpoint), String?)
      endpoints = Array(Endpoint).new

      match = statement.match(/(?:^|[^.\w])(resources?)\s*(?:\(\s*)?['"]([^'"]+)['"]\s*,\s*([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*|unquote\(\s*\w+\s*\))/)
      return {endpoints, nil} unless match

      resource_path = match[2]
      return {endpoints, nil} unless absolute_route_path?(resource_path)
      base_path = scoped_route_path(scope_prefix, resource_path)
      controller = resolve_unquoted_ref(match[3], string_bindings)
      # `only:`/`except:` may sit behind other options (`as:`, `param:`,
      # `name:`), so scan the whole statement rather than anchoring them
      # to the controller argument.
      only_actions = statement.match(/\bonly:\s*\[([^\]]+)\]/).try &.[1]
      except_actions = statement.match(/\bexcept:\s*\[([^\]]+)\]/).try &.[1]

      # A `singleton: true` resource (e.g. a `/session` you always act on
      # without an id) drops the `/:id` member segment and omits `:index`
      # from the default action set. A `param:` option renames the member
      # capture (`param: "tenant_id"` → `/tenants/:tenant_id`).
      singleton = match[1] == "resource" || statement.matches?(/\bsingleton:\s*true\b/)
      param_name = statement.match(/\bparam:\s*["']?(\w+)["']?/).try(&.[1]) || "id"
      member = singleton ? base_path : "#{base_path}/:#{param_name}"

      if only_actions
        actions = only_actions.scan(/:(\w+)/).map { |m| m[1] }
      elsif singleton
        actions = ["show", "create", "update", "delete", "new", "edit"]
      else
        actions = ["index", "show", "create", "update", "delete", "new", "edit"]
      end
      if except_actions
        excluded = except_actions.scan(/:(\w+)/).map { |m| m[1] }
        actions = actions.reject { |action| excluded.includes?(action) }
      end

      actions.each do |action|
        case action
        when "index"
          @route_map[route_map_key(base, "GET", base_path)] = ControllerAction.new(scoped_controller(scope_module, controller), "index") if controller
          endpoints << Endpoint.new(base_path, "GET")
        when "show"
          @route_map[route_map_key(base, "GET", member)] = ControllerAction.new(scoped_controller(scope_module, controller), "show") if controller
          endpoints << Endpoint.new(member, "GET")
        when "create"
          @route_map[route_map_key(base, "POST", base_path)] = ControllerAction.new(scoped_controller(scope_module, controller), "create") if controller
          endpoints << Endpoint.new(base_path, "POST")
        when "update"
          @route_map[route_map_key(base, "PUT", member)] = ControllerAction.new(scoped_controller(scope_module, controller), "update") if controller
          endpoints << Endpoint.new(member, "PUT")
          @route_map[route_map_key(base, "PATCH", member)] = ControllerAction.new(scoped_controller(scope_module, controller), "update") if controller
          endpoints << Endpoint.new(member, "PATCH")
        when "delete"
          @route_map[route_map_key(base, "DELETE", member)] = ControllerAction.new(scoped_controller(scope_module, controller), "delete") if controller
          endpoints << Endpoint.new(member, "DELETE")
        when "new"
          @route_map[route_map_key(base, "GET", "#{base_path}/new")] = ControllerAction.new(scoped_controller(scope_module, controller), "new") if controller
          endpoints << Endpoint.new("#{base_path}/new", "GET")
        when "edit"
          @route_map[route_map_key(base, "GET", "#{member}/edit")] = ControllerAction.new(scoped_controller(scope_module, controller), "edit") if controller
          endpoints << Endpoint.new("#{member}/edit", "GET")
        end
      end

      nested_prefix = nil
      if statement.matches?(/\bdo\s*$/)
        if singleton
          nested_prefix = resource_path
        else
          # The child collection nests under the parent's member
          # capture: the explicit `param:` when given, otherwise the
          # singularized collection name (`/posts` → `:post_id`).
          nested_param = param_name == "id" ? "#{singularize(resource_path.split('/').reject(&.empty?).last? || resource_path)}_id" : param_name
          nested_prefix = Noir::URLPath.join(resource_path, ":#{nested_param}")
        end
      end

      {endpoints, nested_prefix}
    end

    # Phoenix names a nested resource's parent capture after the
    # singularized parent collection (`/posts/:post_id/...`). A small
    # English inflection covers the common cases; an imperfect singular
    # only affects the placeholder name, never the route structure.
    private def singularize(name : String) : String
      return "#{name[0, name.size - 3]}y" if name.ends_with?("ies") && name.size > 3
      return name[0, name.size - 1] if name.ends_with?("s") && name.size > 1
      name
    end

    private def add_standard_route(endpoints : Array(Endpoint),
                                   line : String,
                                   route_macro : String,
                                   http_method : String,
                                   scope_prefix : String,
                                   scope_module : String,
                                   base : String,
                                   string_bindings : Hash(String, String))
      # The `:action` atom is OPTIONAL: Phoenix's `get(path, plug, plug_opts
      # \\ [], opts \\ [])` lets a plug-style route omit it
      # (`get("/metrics", TelemetryUI.Web, [])`,
      # `get("/", WebAppController, [])`). Requiring `, :action` dropped every
      # such route (accent: 9 of ~48 missed). Capture the action when present
      # for the controller/action param map, but emit the endpoint regardless.
      #
      # Once the action is optional the 2nd arg MUST be a real controller
      # module — a capitalized name or `unquote(var)` that is NOT itself a
      # function call. Otherwise HTTP-CLIENT wrappers (common in Elixir) slip
      # through: `post("/api/v1/org/secrets", params, team)` (lowercase var,
      # already excluded by `[A-Z]`) and `post("com.atproto...",
      # Jason.encode!(params), [...])` (a `Module.fn(...)` call). The
      # `(?=\\s*[,)]|\\s*$)` lookahead requires the module reference to be
      # followed by an arg separator / call close — a `(` or `!` (a call)
      # rejects it.
      #
      # Cheap substring gate first: the precompiled regex still has to scan
      # the line, so skip it entirely for the (vast) majority of lines that
      # don't even contain the verb keyword.
      return unless line.includes?(route_macro)
      pattern = STANDARD_ROUTE_PATTERNS[route_macro]
      line.scan(pattern) do |match|
        next unless absolute_route_path?(match[1])
        full_path = scoped_route_path(scope_prefix, match[1])
        endpoint = Endpoint.new(full_path, http_method)
        if (controller = resolve_unquoted_ref(match[2], string_bindings)) && (action = match[3]?)
          @route_map[route_map_key(base, http_method, full_path)] = ControllerAction.new(scoped_controller(scope_module, controller), action)
        end
        endpoints << endpoint
      end
    end

    private def match_route_methods(method : String) : Array(String)
      return ANY_ROUTE_HTTP_METHODS if method == "*"
      [method.upcase]
    end
  end
end
