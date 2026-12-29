require "../../../miniparsers/elixir_source_index"
require "../../engines/elixir_engine"
require "../../../utils/url_path"
require "../../../utils/top_level_split"
require "../../../miniparsers/elixir_request_reads"
require "../../../utils/http_symbols"
require "../../../miniparsers/elixir_comprehension_unroller"

module Analyzer::Elixir
  class Phoenix < ElixirEngine
    analyzer_for "elixir_phoenix"

    private record Scope, prefix : String, namespace : String
    alias Call = Noir::ElixirSourceIndex::Call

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

    # Phoenix supports QUERY through match :query.
    STANDARD_ROUTE_METHODS = {
      "get"     => "GET",
      "post"    => "POST",
      "patch"   => "PATCH",
      "put"     => "PUT",
      "delete"  => "DELETE",
      "options" => "OPTIONS",
      "head"    => "HEAD",
    }
    # File-level gate for the route-extraction pass. Controllers, schemas,
    # views, and most application modules never declare Phoenix routes, but
    # `analyze_file` used to line-scan every `.ex` file anyway. Match the
    # DSL shape (verb + optional paren + string/`unquote`/atom) so common
    # non-route uses like `Map.get(` or `forget` do not force a full scan.
    # Custom route macros collected in the first pass are checked by name
    # separately in `may_contain_phoenix_routes?`.
    PHOENIX_ROUTE_EVIDENCE_RE = /
      \b(?:get|post|put|patch|delete|options|head|match|resources?|scope|socket|live|live_dashboard|forward)
      \s*(?:\(\s*(?:\#[^\n]*\n\s*)*)?(?:["']|~[sS]|unquote\b|:)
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

      content = read_file_content(path)
      loops = router_loops?(content)
      return [] of Endpoint unless loops || may_contain_phoenix_routes?(content)
      lines = content.lines
      expanded = loops ? Noir::ElixirComprehensionUnroller.unroll(lines) : nil
      endpoints = router_endpoints(expanded ? expanded.map(&.[0]) : lines, path, Scope.new("", ""), {} of String => String,
        {} of String => String, expanded, nil, loops ? nil : content)
      endpoints.each { |endpoint| add_plug_path_params(endpoint) }
      endpoints
    end

    # Route macros and files share the same walk. A child's prefix comes
    # from its syntactic parent, even on the same line as another scope.
    private def router_endpoints(lines : Array(String), path : String, outer : Scope,
                                 bindings : Hash(String, String), keywords : Hash(String, String),
                                 expanded : Array(Tuple(String, Int32))?, call_line : Int32?, source : String? = nil) : Array(Endpoint)
      source ||= lines.join('\n')
      syntax = Noir::ElixirSourceIndex.parse(source)
      endpoints = [] of Endpoint
      base = configured_base_for(path)
      current_module = syntax.calls.find { |call| call.target == "defmodule" }.try(&.value(0)) unless @route_macros.empty?
      scopes = {} of Int32 => Scope
      binding_row = 0
      syntax.calls.each do |call|
        next if call.nested || call.target == "defmacro" || syntax.owner(call, ["defmacro"])
        while binding_row <= call.row && binding_row < lines.size
          update_elixir_string_bindings(bindings, lines[binding_row], keywords)
          binding_row += 1
        end
        scope = call.owner.try { |id| scopes[id]? } || outer
        scopes[call.id] = scope if call.block
        next if scope.prefix == UNKNOWN_SCOPE
        if call.target == "scope" && call.block
          scopes[call.id] = route_scope(scope, call, bindings)
          next
        end
        line_number = call_line || (expanded ? expanded[call.row][1] : call.row) + 1
        if !call_line && !@route_macros.empty? && (invocation = route_macro_invocation(call, current_module))
          endpoints.concat(endpoints_from_route_macro(invocation, path, line_number, scope.prefix, scope.namespace))
          next
        end
        if call.target.in?("resource", "resources")
          found, nested = resource_routes(call, scope.prefix, scope.namespace, base, bindings)
          if call.block
            scopes[call.id] = nested ? Scope.new(Noir::URLPath.join(scope.prefix, nested), scope.namespace) : Scope.new(UNKNOWN_SCOPE, "")
          end
        else
          found = routes_for_call(call, scope.prefix, scope.namespace, base, bindings)
        end
        found.each do |endpoint|
          next if endpoint.method.empty?
          endpoint.details = Details.new(PathInfo.new(path, line_number))
          endpoints << endpoint
        end
      end
      endpoints
    end

    UNKNOWN_SCOPE = "\0"

    private def route_scope(parent : Scope, call : Call, bindings : Hash(String, String)) : Scope
      path = call.args.first? || call.options["path"]?
      prefix = ""
      if path
        prefix = if literal = route_literal(path)
                   literal
                 elsif path.text.starts_with?('@')
                   bindings[path.text]?.try { |value| normalize_elixir_interpolation(value) }
                 elsif path.text.starts_with?("unquote(")
                   resolve_unquoted_ref(path.text, bindings).try { |value| normalize_elixir_interpolation(value) }
                 else
                   return Scope.new(UNKNOWN_SCOPE, "")
                 end
      end
      return Scope.new(UNKNOWN_SCOPE, "") unless prefix
      mod = call.value(1) || call.options["alias"]?.try(&.text) || ""
      Scope.new(Noir::URLPath.join(parent.prefix, prefix), combine_scope_modules(parent.namespace, mod))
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

    def extract_controller_params
      # Find all controller files and extract parameters. Pulls from the
      # detector-built file_map so subtree pruning and --exclude-path
      # apply to this pass too. Files are already registered in
      # CodeLocator; skip the redundant `File.exists?` syscall.
      return if @controller_endpoint_index.empty?
      get_files_by_extension(".ex").each do |controller_path|
        next if elixir_test_path?(controller_path)
        next unless base_paths.any? { |base| path_under_root?(controller_path, base) }

        # A route names its plug by module, not by file: a controller need
        # not live in a `*_controller.ex` file (`Controllers.Goals` in
        # `controllers/goals.ex`). Any other file is read as a controller
        # only when its module is the fully-qualified one a route names.
        conventional = controller_path.ends_with?("_controller.ex")
        next unless conventional || @bases_with_fq_controller_keys.includes?(configured_base_for(controller_path))

        content = read_file_content(controller_path)
        # Action heads always bind `conn` (see the signature matcher
        # below). Controllers that never mention it cannot contribute
        # params, callees, or code-path attachments — skip them.
        next unless content.includes?("conn")

        syntax = Noir::ElixirSourceIndex.parse(content)
        # Multiple modules can define the same action or private helper
        # in one source. Keep declarations with their lexical module.
        declarations = {} of Int32? => Array(Call)
        owners = ["defmodule"]
        syntax.calls.each do |call|
          next if call.nested || !call.target.in?("def", "defp", "operation")
          owner = syntax.owner(call, owners)
          next if call.target == "operation" && call.owner != owner.try(&.id)
          (declarations[owner.try(&.id)] ||= [] of Call) << call
        end
        lines = nil
        declarations.each do |id, calls|
          next unless conventional || id
          name = id ? syntax.calls[id].value(0) : File.basename(controller_path, ".ex")
          next unless name
          actions = endpoints_for_controller(name, controller_path, fq_only: !conventional)
          next if actions.empty?
          lines ||= content.lines if callees_needed?
          extract_params_from_controller(syntax, calls, name, controller_path, actions, lines)
        end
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

      return false if @route_macros.empty?
      content.scan(ROUTE_MACRO_NAME_RE) do |match|
        return true if @route_macro_names.includes?(match[0])
      end
      content.scan(ROUTE_MACRO_USE_RE) do |match|
        return true if @route_using_modules.includes?(match[1])
      end

      false
    end

    private def extract_params_from_controller(syntax : Noir::ElixirSourceIndex, calls : Array(Call),
                                               controller_name : String, controller_path : String,
                                               endpoints_by_action : Hash(String, Array(Int32)), lines : Array(String)?)
      spec_params = open_api_spex_params(calls)
      defp_blocks = private_function_blocks(syntax, calls)
      calls.each do |call|
        next unless call.target == "def" && call.block
        action_name = call.definition_name || next
        matching_endpoints = endpoints_by_action[action_name]? || next
        head = syntax.head(call) || next
        next unless conn_first_arg?(head)
        index = call.row
        body_start = call.body_row
        block_end = call.end_row
        callees = lines ? callees_from_function_block(lines, body_start, block_end, controller_path) : nil

        param_keys, params_var = action_param_keys(head)
        params = [] of Param
        collect_request_params(syntax, call, params_var, params, param_keys)
        unless defp_blocks.empty?
          visited = Set(Int32).new
          syntax.each_body_call(call) do |invocation|
            next unless invocation.first_input == "conn"
            helpers = defp_blocks[{invocation.target, invocation.arity}]? || next
            helpers.each do |helper|
              collect_request_params(syntax, helper, nil, params, param_keys) if visited.add?(helper.id)
            end
          end
        end

        matching_endpoints.each do |result_index|
          endpoint = @result[result_index]
          append_code_path(endpoint.details, PathInfo.new(controller_path, index + 1))
          # The first clause of a multi-clause action is its definition site.
          endpoint.handler ||= Handler.new("#{controller_name}.#{action_name}", controller_path, index + 1)

          params.each { |param| endpoint.push_param(param) }
          spec_params[action_name]?.try &.each { |param| endpoint.push_param(param) }
          unless param_keys.empty?
            path_names = if endpoint.url.includes?(':') || endpoint.url.includes?('*')
                           endpoint.url.scan(/[:*](\w+)/).map(&.[1])
                         end
            param_type = endpoint.method == "GET" ? "query" : "form"
            param_keys.each do |key|
              endpoint.push_param(Param.new(key, "", param_type)) unless path_names.try(&.includes?(key))
            end
          end

          attach_elixir_callees(endpoint, callees) if callees
          @result[result_index] = endpoint
        end
      end
    end

    private def collect_request_params(syntax : Noir::ElixirSourceIndex, call : Call, params_var : String?,
                                       params : Array(Param), param_keys : Array(String)) : Nil
      Noir::ElixirRequestReads.each(syntax, call, params_var) do |key, kind|
        if kind == "params"
          param_keys << key
        else
          params << Param.new(key, "", kind)
        end
      end
    end

    # An action can pass conn to a private helper. Index the callable
    # arities (including defaults) and only follow direct local calls.
    private def private_function_blocks(syntax : Noir::ElixirSourceIndex, calls : Array(Call))
      blocks = {} of Tuple(String, Int32) => Array(Call)
      calls.each do |call|
        next unless call.target == "defp" && call.block
        head = syntax.head(call) || next
        next unless conn_first_arg?(head)
        defaults = head.args.count(&.text.includes?("\\\\"))
        (head.arity - defaults).upto(head.arity) do |arity|
          (blocks[{head.target, arity}] ||= [] of Call) << call
        end
      end
      blocks
    end

    # OpenApiSpex declares an action's inputs next to it:
    # `operation(:index, parameters: [limit: [in: :query, ...]])` or
    # `parameters: [Operation.parameter(:id, :path, :integer, "…")]`.
    # Returns action name -> declared query/path/header/cookie params.
    private def open_api_spex_params(calls : Array(Call)) : Hash(String, Array(Param))
      found = Hash(String, Array(Param)).new
      calls.each do |call|
        next unless call.target == "operation"
        action = call.value(0).try(&.match(/\A:([a-z_]\w*[!?]?)\z/)).try(&.[1]) || next
        items = call.options["parameters"]?.try(&.items) || next
        items.each do |item|
          if options = item.options
            key = item.name
            location = options["in"]? || next
          elsif (args = item.args) && item.name.in?("parameter", "Operation.parameter", "OpenApiSpex.Operation.parameter")
            key = args[0]?.try(&.match(/\A:(\w+)\z/)).try(&.[1]) || next
            location = args[1]? || next
          else
            next
          end
          next unless location.in?(":query", ":path", ":header", ":cookie")
          (found[action] ||= [] of Param) << Param.new(key, "", location.lchop(':'))
        end
      end
      found
    end

    # The head's first argument binds the connection: `conn`, `_conn`, or a
    # pattern bound to it (`%Plug.Conn{assigns: %{site: site}} = conn`,
    # whose commas a flat match cannot see past).
    private def conn_first_arg?(head : Call) : Bool
      first = head.value(0) || return false
      first.matches?(/\A\s*_?conn\b|\A\s*%[^{]*\{.*\bconn\s*\z/m)
    end

    # Return the top-level keys from the head pattern and the variable
    # bound to the whole params map for subsequent body reads.
    private def action_param_keys(head : Call) : Tuple(Array(String), String?)
      keys = [] of String
      pattern = head.value(1) || return {keys, nil}

      if (map_open = pattern.index("%{")) && (inner = enclosed_span(pattern[(map_open + 1)..], '{', '}'))
        split_top_level_commas(inner).each do |entry|
          if key = entry.match(/\A\s*"([^"]+)"\s*=>/)
            keys << key[1]
          end
        end
      end

      # `params`, `%{...} = params` or `params = %{...}` binds the whole map.
      bound = pattern.match(/(?:\A|[^=]=)\s*([a-z]\w*)\s*\z/) || pattern.match(/\A([a-z]\w*)\s*=[^>]/)
      {keys, bound.try(&.[1])}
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

        syntax = Noir::ElixirSourceIndex.parse(content)
        local = [] of Tuple(String, RouteMacro)
        syntax.calls.each do |call|
          next unless call.target == "defmacro" && call.block
          name = call.definition_name || next
          signature = call.header
          body_lines = (call.inline ? call.body : call.body.lchop("do").rchop("end")).lines
          default_bindings = Hash(String, String).new
          update_elixir_string_bindings(default_bindings, signature)
          body_lines.each { |body_line| update_elixir_string_bindings(default_bindings, body_line) }
          module_name = syntax.owner(call, ["defmodule"]).try(&.value(0))
          route_macro = RouteMacro.new(
            name,
            module_name,
            syntax.head(call).try(&.args.compact_map { |arg| arg.text.match(/\A(\w+)/).try(&.[1]) }) || [] of String,
            default_bindings,
            body_lines
          )

          local << {name, route_macro}
          local << {"#{module_name}.#{name}", route_macro} if module_name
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

    private def route_macro_invocation(call : Call, current_module : String?) : RouteMacroInvocation?
      name = call.name
      module_name = call.target.includes?('.') ? call.target.rpartition('.').first : nil
      if call.target == "use"
        module_name = call.value(0) || return
        name = "__using__"
      end
      route_macro = if module_name
                      @route_macros["#{module_name}.#{name}"]?
                    elsif current_module && @route_macros.has_key?("#{current_module}.#{name}")
                      @route_macros["#{current_module}.#{name}"]
                    elsif !ROUTER_DSL_NAMES.includes?(name)
                      @route_macros[name]?
                    end
      return unless route_macro

      positional = call.target == "use" ? [] of String : call.args.compact_map { |arg| literal_macro_value(arg.text) }
      keywords = {} of String => String
      call.options.each do |key, arg|
        literal_macro_value(arg.text).try { |value| keywords[key] = value }
      end
      RouteMacroInvocation.new(route_macro, positional, keywords)
    end

    private def literal_macro_value(value : String) : String?
      stripped = value.strip
      if match = stripped.match(/^["']([^"']+)["']$/)
        match[1]
      elsif stripped.matches?(/^[A-Z]\w*(?:\.[A-Z]\w*)*$/)
        stripped
      end
    end

    private def split_top_level_commas(text : String) : Array(String)
      Noir::TopLevelSplit.split(text, ',', Noir::TopLevelSplit::Rules::SHARED_DEPTH_RAW)
    end

    private def endpoints_from_route_macro(invocation : RouteMacroInvocation,
                                           path : String,
                                           call_line : Int32,
                                           outer_scope_prefix : String,
                                           outer_scope_module : String) : Array(Endpoint)
      route_macro = invocation.route_macro
      bindings = route_macro.default_bindings.dup
      route_macro.param_names.each_with_index do |param_name, index|
        if value = invocation.positional_args[index]?
          bindings[param_name] = value
        end
      end

      body_lines = route_macro.body_lines
      if body_lines.any? { |line| Noir::ElixirComprehensionUnroller.loop_head?(line) }
        body_lines = Noir::ElixirComprehensionUnroller.unroll(body_lines).map(&.[0])
      end
      router_endpoints(body_lines, path, Scope.new(outer_scope_prefix, outer_scope_module), bindings, invocation.keyword_args, nil, call_line)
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

    private def normalize_controller_ref(controller : String) : String
      normalized = controller.downcase.gsub("_controller", "controller")
      normalized.ends_with?("controller") ? normalized[0, normalized.size - "controller".size] : normalized
    end

    private def router_loops?(content : String) : Bool
      (content.includes?("Router") || content.includes?(":router")) &&
        ((content.includes?("for ") && content.includes?("<-")) || content.includes?("Enum.each"))
    end

    private def combine_scope_modules(left : String, right : String) : String
      return right if left.empty?
      return left if right.empty?
      return right if right.starts_with?("#{left}.")
      "#{left}.#{right}"
    end

    # Only actual interpolation nodes become placeholders. A raw sigil or
    # escaped marker can contain exactly the same text as an expression.
    private def route_literal(arg : Noir::ElixirSourceIndex::Argument) : String?
      arg.interpolate { |expression| "{#{expression.strip.lstrip('@')}}" }
    end

    private def scoped_route_path(scope : String, route : String) : String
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

    def line_to_endpoint(line : String, file_path : String, scope_prefix : String = "", scope_module : String = "",
                         base : String = @base_path, string_bindings : Hash(String, String) = Hash(String, String).new) : Array(Endpoint)
      Noir::ElixirSourceIndex.parse(line).calls.reject(&.nested).flat_map do |call|
        routes_for_call(call, scope_prefix, scope_module, base, string_bindings)
      end
    end

    private def routes_for_call(call : Call, prefix : String, mod : String, base : String, bindings : Hash(String, String)) : Array(Endpoint)
      endpoints = [] of Endpoint
      verb = call.target
      offset = verb == "match" && call.value(0).to_s.starts_with?(':') ? 1 : 0
      arg = call.args[offset]? || return endpoints
      route = route_literal(arg) || return endpoints
      return endpoints unless absolute_route_path?(route)
      path = scoped_route_path(prefix, route)
      target = call.value(offset + 1)
      case verb
      when "socket", "live", "live_dashboard"
        endpoint = Endpoint.new(path, "GET")
        endpoint.protocol = "ws" if verb == "socket"
        endpoints << endpoint
      when "forward"
        target ||= call.options["to"]?.try(&.text)
        return endpoints if target && resolve_plug_router(target, mod, @plug_routers)
        endpoints << Endpoint.new(forward_mount_url(path), "ANY")
      else
        if verb == "match"
          methods = offset == 1 ? match_route_methods(call.value(0).to_s.lchop(':')) : call.options["via"]?.try(&.atoms.map(&.upcase))
          return endpoints unless methods
        else
          method = STANDARD_ROUTE_METHODS[verb]? || return endpoints
          methods = [method]
        end
        return endpoints unless target && (target.matches?(/\A[A-Z]\w*(?:\.[A-Za-z_]\w*)*\z/) || target.starts_with?("unquote("))
        controller = resolve_unquoted_ref(target, bindings)
        action = call.value(offset + 2)
        methods.each do |http_method|
          if controller && action && action.starts_with?(':')
            @route_map[route_map_key(base, http_method, path)] = ControllerAction.new(scoped_controller(mod, controller), action.lchop(':'))
          end
          endpoints << Endpoint.new(path, http_method)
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
    private def resource_routes(call : Call, scope_prefix : String, scope_module : String, base : String,
                                string_bindings : Hash(String, String)) : Tuple(Array(Endpoint), String?)
      endpoints = [] of Endpoint
      resource_path = call.literal(0) || return {endpoints, nil}
      return {endpoints, nil} unless absolute_route_path?(resource_path)
      target = call.value(1) || return {endpoints, nil}
      base_path = scoped_route_path(scope_prefix, resource_path)
      controller = resolve_unquoted_ref(target, string_bindings)
      only_actions = call.options["only"]?
      except_actions = call.options["except"]?
      singleton = call.target == "resource" || call.options["singleton"]?.try(&.text) == "true"
      param_name = call.options["param"]?.try { |arg| arg.literal || arg.text.lchop(':') } || "id"
      member = singleton ? base_path : "#{base_path}/:#{param_name}"

      if only_actions
        actions = only_actions.atoms
      elsif singleton
        actions = ["show", "create", "update", "delete", "new", "edit"]
      else
        actions = ["index", "show", "create", "update", "delete", "new", "edit"]
      end
      if except_actions
        excluded = except_actions.atoms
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
      if call.block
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

    private def match_route_methods(method : String) : Array(String)
      return ANY_ROUTE_HTTP_METHODS if method == "*"
      [method.upcase]
    end
  end
end
