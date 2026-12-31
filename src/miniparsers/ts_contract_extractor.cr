require "../ext/tree_sitter/tree_sitter"
require "../utils/url_path"

module Noir
  # Contract-first TypeScript routers, where routes are declared as data
  # (a contract object or a builder chain) rather than as `app.get(...)`
  # calls:
  #
  # ```
  # // ts-rest
  # c.router({ getPost: { method: 'GET', path: '/posts/:id' } }, { pathPrefix: '/api' })
  # // oRPC
  # os.route({ method: 'GET', path: '/planets/{id}' }).input(z.object({ id: z.number() }))
  # // Effect HttpApi
  # HttpApiGroup.make("users").add(HttpApiEndpoint.get("findById", "/users/:id")).prefix("/v1")
  # ```
  #
  # Zod `z.object({...})` / Effect `Schema.Struct({...})` keys are read as
  # the request fields. Top-level declarations referenced from another
  # router (`posts: postsContract`, `.add(UsersGroup)`) are resolved within
  # the file so the outer prefix applies, and are then not reported on
  # their own a second time.
  #
  # Effect also links imports and re-exports from files selected for the same scan.
  module TSContractExtractor
    extend self

    class Route
      getter path : String
      @path_names : Set(String)?
      getter method : String
      # 1-based.
      getter line : Int32
      # {name, param_type}
      getter params = [] of Tuple(String, String)

      def initialize(@method : String, @path : String, @line : Int32)
      end

      def path=(value : String) : String
        @path_names = nil
        @path = value
      end

      def add_fields(names : Array(String), type : String)
        return if names.empty?
        path_names = path_param_names if type.in?("query", "json") && (@path.includes?(':') || @path.includes?('{') || @path.includes?('*'))
        # Avoid a temporary hash table for the small field sets typical
        # of headers and URL parameters. Bound both sides of the scan.
        if names.size <= 4 && @params.size <= 8
          names.each do |name|
            next if path_names && path_names.includes?(name)
            param = {name, type}
            @params << param unless @params.includes?(param)
          end
          return
        end
        # Compare names only within the incoming location. Pre-size the
        # index for wide schemas instead of growing one tuple per field.
        seen = Set(String).new(names.size)
        @params.each { |name, location| seen << name if location == type }
        names.each do |name|
          next if path_names && path_names.includes?(name)
          @params << {name, type} if seen.add?(name)
        end
      end

      private def path_param_names : Set(String)
        if cached = @path_names
          return cached
        end
        names = Set(String).new
        @path.split('/').each do |segment|
          if segment.starts_with?(':') || segment.starts_with?('*')
            URLPath.each_name(segment, URLPath::COLON_OR_STAR) { |name| names << name }
          elsif segment.starts_with?('{') && segment.ends_with?('}')
            names << URLPath.template_name(segment[1..-2]).lstrip('+')
          end
        end
        @path_names = names
      end
    end

    MAX_ROUTER_DEPTH          =    128
    MAX_ALIAS_DEPTH           =     16
    MAX_RESOLVES              = 10_000
    MAX_EXPANDED_STRING_BYTES = 65_536

    # Field IDs and symbol numbers differ across JS, TypeScript and TSX.
    # Keep only grammar metadata here. AST nodes stay in the parse context.
    private class Grammar
      getter function_id : UInt16
      getter arguments_id : UInt16
      getter object_id : UInt16
      getter property_id : UInt16
      getter key_id : UInt16
      getter value_id : UInt16

      def initialize(language : LibTreeSitter::TSLanguage)
        @function_id = TreeSitter.field_id(language, "function")
        @arguments_id = TreeSitter.field_id(language, "arguments")
        @object_id = TreeSitter.field_id(language, "object")
        @property_id = TreeSitter.field_id(language, "property")
        @key_id = TreeSitter.field_id(language, "key")
        @value_id = TreeSitter.field_id(language, "value")
        @types = Array(String?).new(LibTreeSitter.ts_language_symbol_count(language).to_i) do |i|
          ptr = LibTreeSitter.ts_language_symbol_name(language, i.to_u16)
          String.new(ptr) unless ptr.null?
        end
      end

      def type(node : LibTreeSitter::TSNode) : String
        @types[LibTreeSitter.ts_node_symbol(node).to_i]? || TreeSitter.node_type(node)
      end

      def unwrap(node : LibTreeSitter::TSNode) : LibTreeSitter::TSNode
        case type(node)
        when "parenthesized_expression", "as_expression", "satisfies_expression", "non_null_expression", "type_assertion"
          TreeSitter.unwrap_expression(node)
        else
          node
        end
      end
    end

    private GRAMMARS = {LibTreeSitter.tree_sitter_javascript, LibTreeSitter.tree_sitter_typescript, LibTreeSitter.tree_sitter_tsx}.to_h do |language|
      {language, Grammar.new(language)}
    end

    private class Context
      FUNCTION_SCOPES = {"function_declaration", "function_expression", "arrow_function", "method_definition", "generator_function_declaration", "generator_function"}
      CLASS_SCOPES    = {"class", "class_declaration", "abstract_class_declaration"}

      getter source : String
      getter decls = {} of String => LibTreeSitter::TSNode
      getter constants = Set(String).new
      getter used = Set(String).new
      getter schema_cache = {} of Pointer(Void) => Array(String)
      @active_routers = Set(Pointer(Void)).new
      getter active_schemas = Set(Pointer(Void)).new
      property schema_cutoffs = 0
      property schema_visits = 0
      property spread_visits = 0
      @active = Set(String).new
      @resolves = 0
      @mounts = 0
      @shadows : Hash(String, Array(Tuple(UInt32, UInt32)))?

      getter grammar : Grammar
      property effect_bindings : EffectBindings?
      property? nested_effect = false

      def initialize(@source : String, @root : LibTreeSitter::TSNode, path : String)
        @grammar = GRAMMARS[TreeSitter.js_family_language(path)]
      end

      # Only immutable top-level bindings can seed literal propagation.
      # A nearer parameter or declaration hides them even when its value
      # cannot be resolved by this file-level reader.
      def static_decl(node : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
        name = TreeSitter.node_text(node, @source)
        visible_decl(node, name) if @constants.includes?(name)
      end

      def visible_decl(node : LibTreeSitter::TSNode, name : String) : LibTreeSitter::TSNode?
        decl = @decls[name]? || return
        decl unless shadowed?(node, name)
      end

      def shadowed?(node, name) : Bool
        shadows = @shadows ||= index_shadows(@root)
        if ranges = shadows[name]?
          offset = LibTreeSitter.ts_node_start_byte(node)
          range = ranges.bsearch { |span| span[0] <= offset }
          return true if range && offset < range[1]
        end
        false
      end

      def visit_schema?(depth, limit = 32)
        return true if depth <= limit && (@schema_visits += 1) <= MAX_RESOLVES
        @schema_cutoffs += 1
        false
      end

      def scope?(type)
        FUNCTION_SCOPES.includes?(type) || CLASS_SCOPES.includes?(type) || type.in?("statement_block", "switch_body", "catch_clause", "for_statement", "for_in_statement")
      end

      # ts_node_parent searches from the root on every step. Index only
      # scopes that hide file-level names, once on the first lookup. The
      # explicit stack also handles generated chains beyond MAX_AST_DEPTH.
      private def index_shadows(root : LibTreeSitter::TSNode)
        shadows = {} of String => Array(Tuple(UInt32, UInt32))
        stack = [root]
        while scope = stack.pop?
          type = @grammar.type(scope)
          if scope?(type)
            start = LibTreeSitter.ts_node_start_byte(scope)
            finish = LibTreeSitter.ts_node_end_byte(scope)
            scope_bindings(scope).each do |name|
              next unless @decls.has_key?(name) || @effect_bindings.try(&.includes?(name))
              ranges = shadows[name] ||= [] of Tuple(UInt32, UInt32)
              # Right-to-left preorder gives decreasing starts. Discard
              # nested ranges already covered by an enclosing binding.
              next if (last = ranges.last?) && last[0] <= start && finish <= last[1]
              ranges << {start, finish}
            end
          end
          TreeSitter.each_named_child(scope) do |child|
            stack << child unless LibTreeSitter.ts_node_named_child_count(child) == 0
          end
        end
        shadows
      end

      private def scope_bindings(scope : LibTreeSitter::TSNode) : Set(String)
        names = Set(String).new
        type = @grammar.type(scope)
        parameters = TreeSitter.field(scope, "parameters")
        if parameters
          TreeSitter.each_named_arg(parameters) do |param|
            add_bindings(TreeSitter.field(param, "pattern") || param, names)
          end
        elsif parameter = TreeSitter.field(scope, "parameter")
          add_bindings(parameter, names)
        end
        if FUNCTION_SCOPES.includes?(type)
          unless type == "method_definition"
            TreeSitter.field(scope, "name").try { |name| add_bindings(name, names) }
          end
          TreeSitter.field(scope, "body").try { |body| var_bindings(body, names) }
        elsif CLASS_SCOPES.includes?(type)
          TreeSitter.field(scope, "name").try { |name| add_bindings(name, names) }
        elsif type == "for_in_statement"
          TreeSitter.field(scope, "left").try { |left| add_bindings(left, names) }
        end
        block_bindings(scope, names)
        names
      end

      private def block_bindings(scope : LibTreeSitter::TSNode, names : Set(String))
        TreeSitter.each_named_child(scope) do |child|
          case TreeSitter.node_type(child)
          when "lexical_declaration", "variable_declaration"
            TreeSitter.each_named_child(child) do |decl|
              TreeSitter.field(decl, "name").try { |pattern| add_bindings(pattern, names) }
            end
          when "class_declaration", "abstract_class_declaration", "function_declaration", "generator_function_declaration", "enum_declaration"
            TreeSitter.field(child, "name").try { |pattern| add_bindings(pattern, names) }
          when "switch_case", "switch_default"
            block_bindings(child, names)
          end
        end
      end

      # `var` belongs to the enclosing function even when declared in an
      # if/loop block. Nested functions and classes own their declarations.
      private def var_bindings(node : LibTreeSitter::TSNode, names : Set(String))
        TreeSitter.each_named_child(node) do |child|
          type = TreeSitter.node_type(child)
          next if FUNCTION_SCOPES.includes?(type) || CLASS_SCOPES.includes?(type)
          if type == "variable_declaration"
            TreeSitter.each_named_child(child) do |decl|
              TreeSitter.field(decl, "name").try { |pattern| add_bindings(pattern, names) }
            end
          else
            var_bindings(child, names)
          end
        end
      end

      private def add_bindings(pattern : LibTreeSitter::TSNode, names : Set(String))
        case TreeSitter.node_type(pattern)
        when "identifier", "type_identifier", "shorthand_property_identifier_pattern"
          names << TreeSitter.node_text(pattern, @source)
        when "assignment_pattern", "object_assignment_pattern"
          TreeSitter.field(pattern, "left").try { |left| add_bindings(left, names) }
        when "pair_pattern"
          TreeSitter.field(pattern, "value").try { |value| add_bindings(value, names) }
        else
          TreeSitter.each_named_child(pattern) { |part| add_bindings(part, names) }
        end
      end

      # Resolution through router arguments can re-enter an object
      # without passing through resolve (e.g. entries.x = c.router(entries)).
      def with_router(obj : LibTreeSitter::TSNode, &)
        return if @active_routers.size >= MAX_ROUTER_DEPTH || (@mounts += 1) > MAX_RESOLVES
        return unless @active_routers.add?(obj.id)
        previous = @spread_visits
        begin
          @spread_visits = 0
          yield
        ensure
          @spread_visits = previous
          @active_routers.delete(obj.id)
        end
      end

      # Yields a top-level declaration's value, marking it as consumed by
      # an outer router. Re-entry on a cycle (`a = c.router({ b: a })`) is
      # skipped, and the budget stops a file whose routers each reference
      # the next one several times from re-walking exponentially.
      def resolve(ref : LibTreeSitter::TSNode, & : LibTreeSitter::TSNode -> Array(Route)) : Array(Route)
        name = TreeSitter.node_text(ref, @source)
        node = visible_decl(ref, name)
        return [] of Route if node.nil? || @active.includes?(name) || (@resolves += 1) > MAX_RESOLVES
        @used << name
        @active << name
        begin
          yield node
        ensure
          @active.delete(name)
        end
      end
    end

    # Curried schema classes: `Schema.Class<X>("X")({ ...fields })`.
    SCHEMA_CLASS_CALLS = Set{"Class", "TaggedClass", "TaggedRequest", "TaggedError"}
    # Schema combinators whose argument contributes fields.
    SCHEMA_MERGE_CALLS = Set{"extend", "safeExtend", "merge", "and", "or"}

    SCHEMA_OBJECT_CALLS = Set{"object", "strictObject", "looseObject", "Struct"}
    QUERY_METHODS       = Set{"GET", "HEAD"}
    HTTP_METHODS        = Set{"GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "CONNECT", "TRACE", "QUERY"}
    NOT_ORPC_KEYS       = {"handler", "options", "config"}
    ORPC_WILDCARD       = /\{\+(\w+)\}/
    EFFECT_VERBS        = {
      "get" => "GET", "post" => "POST", "put" => "PUT", "patch" => "PATCH",
      "del" => "DELETE", "delete" => "DELETE", "head" => "HEAD", "options" => "OPTIONS", "query" => "QUERY",
    }
    EFFECT_FIELDS  = {"setPayload" => "payload", "setUrlParams" => "query", "setHeaders" => "header"}
    TS_REST_FIELDS = {"body" => "json", "query" => "query", "headers" => "header"}

    # --- ts-rest -----------------------------------------------------------

    def ts_rest(source : String, path : String = "") : Array(Route)
      extract(source, path) { |node, ctx| ts_rest_routes(node, "", ctx) }
    end

    # `<x>.router(entries, options)` with inline or named objects.
    private def ts_rest_routes(node : LibTreeSitter::TSNode, prefix : String, ctx : Context) : Array(Route)
      if obj = router_call_object(node, ctx)
        prefix = ts_rest_prefix(node, prefix, ctx)
        return ts_rest_entries(obj, prefix, ctx)
      end
      descend(node) { |child| ts_rest_routes(child, prefix, ctx) }
    end

    private def ts_rest_prefix(call, prefix, ctx) : String
      options = second_arg(call, ctx).try { |arg| object_node(arg, ctx) }
      URLPath.join(prefix, object_string(options, "pathPrefix", ctx) || "")
    end

    private def ts_rest_entries(obj : LibTreeSitter::TSNode, prefix : String, ctx : Context) : Array(Route)
      router_routes(obj, prefix, ctx, :ts_rest) { |value, mount| ts_rest_entry(value, mount, ctx) }
    end

    private def ts_rest_entry(value : LibTreeSitter::TSNode, prefix : String, ctx : Context, *, wrapped = false) : Array(Route)
      case TreeSitter.node_type(value)
      when "object"
        # Read the final values before expanding schemas. A later body
        # replaces the complete spread body, even if their keys differ.
        props = properties(value, ctx)
        method = props["method"]?.try { |field| string_value(field, ctx) }
        path = props["path"]?.try { |field| string_value(field, ctx) }
        # A plain nested object is a sub-router too.
        unless method && path
          return [] of Route if wrapped
          return ts_rest_entries(value, prefix, ctx)
        end
        return [] of Route unless HTTP_METHODS.includes?(method.upcase)

        route = Route.new(method.upcase, URLPath.join(prefix, path), TreeSitter.node_start_row(value) + 1)
        props.each do |key, field_value|
          TS_REST_FIELDS[key]?.try { |type| route.add_fields(schema_fields(field_value, ctx), type) }
        end
        [route]
      when "identifier", "shorthand_property_identifier"
        ctx.resolve(value) { |decl| ts_rest_entry(decl, prefix, ctx) }
      when "call_expression"
        # Nested `c.router(...)`, or the older `c.query({...})` /
        # `c.mutation({...})` wrappers around a route object.
        if nested = router_call_object(value, ctx)
          ts_rest_entries(nested, ts_rest_prefix(value, prefix, ctx), ctx)
        elsif call_property(value, ctx).in?("query", "mutation") && (arg = first_arg(value, ctx)) && (config = object_node(arg, ctx))
          ts_rest_entry(config, prefix, ctx, wrapped: true)
        else
          [] of Route
        end
      else
        [] of Route
      end
    end

    private def router_call_object(node : LibTreeSitter::TSNode, ctx : Context) : LibTreeSitter::TSNode?
      return unless call_property(node, ctx) == "router"
      arg = first_arg(node, ctx)
      arg.try { |value| object_node(value, ctx, consume: true) }
    end

    # --- oRPC --------------------------------------------------------------

    def orpc(source : String, path : String = "") : Array(Route)
      extract(source, path) { |node, ctx| orpc_routes(node, "", ctx) }
    end

    # A procedure chain carrying `.route({ path })`, in any link order
    # (`os.input(...).route(...)` is as valid as the reverse). Procedures
    # without `.route()` are RPC-only and not reported. `.router({...})`
    # applies the chain's `.prefix('/x')` to every procedure it holds.
    private def orpc_routes(node : LibTreeSitter::TSNode, prefix : String, ctx : Context) : Array(Route)
      links = chain_links(node, ctx)
      if (route_call = links.find { |l| l[0] == "route" }) && (route_arg = first_arg(route_call[1], ctx)) && (config = object_node(route_arg, ctx))
        # A `handler` / `options` / `config` key is Hapi's / Fastify's
        # `server.route({...})`, not oRPC.
        props = properties(config, ctx)
        if NOT_ORPC_KEYS.none? { |key| props.has_key?(key) } && (path = props["path"]?.try { |value| string_value(value, ctx) })
          declared_method = props["method"]?.try { |value| string_value(value, ctx) }
          return [] of Route if !declared_method && props.has_key?("method")
          method = (declared_method || "POST").upcase
          return [] of Route unless HTTP_METHODS.includes?(method)
          # `{+rest}` is oRPC's catch-all segment, a path param like `{id}`.
          path = path.gsub(ORPC_WILDCARD, "{\\1}")
          route = Route.new(method, URLPath.join(prefix, path), TreeSitter.call_name_row(route_call[1]) + 1)
          links.find { |l| l[0] == "input" }.try do |input|
            first_arg(input[1], ctx).try { |schema| route.add_fields(schema_fields(schema, ctx), QUERY_METHODS.includes?(method) ? "query" : "json") }
          end
          return [route]
        end
      end

      if (router = links.find { |l| l[0] == "router" }) && (routes = first_arg(router[1], ctx))
        return orpc_value(routes, orpc_prefix(links, prefix, ctx), ctx)
      end

      return descend(node) { |child| orpc_routes(child, prefix, ctx) } if links.empty?

      # Not a procedure: visit the chain head and each link's arguments
      # once, rather than re-reading the chain from every inner link.
      routes = [] of Route
      links.each { |link| each_arg(link[1], ctx) { |arg| routes.concat(orpc_routes(arg, prefix, ctx)) } }
      head = receiver(links.last[1], ctx)
      head ? routes.concat(orpc_routes(head, prefix, ctx)) : routes
    end

    private def orpc_prefix(links, prefix, ctx) : String
      link = links.find { |l| l[0] == "prefix" } || return prefix
      path = first_arg(link[1], ctx).try { |arg| string_value(arg, ctx) }
      path ? URLPath.join(prefix, path) : prefix
    end

    # A router entry: a procedure, a nested router object, or either one
    # named by a same-file declaration (`router(sub)`, `{ ...sub }`).
    private def orpc_value(value : LibTreeSitter::TSNode, prefix : String, ctx : Context) : Array(Route)
      case TreeSitter.node_type(value)
      when "identifier", "shorthand_property_identifier"
        ctx.resolve(value) { |decl| orpc_value(decl, prefix, ctx) }
      when "object"
        router_routes(value, prefix, ctx, :orpc) { |entry, mount| orpc_value(entry, mount, ctx) }
      else
        orpc_routes(value, prefix, ctx)
      end
    end

    # The links of `a.b(1).c(2)` as {"c", call}, {"b", call}, outermost first.
    private def chain_links(node : LibTreeSitter::TSNode, ctx : Context) : Array(Tuple(String, LibTreeSitter::TSNode))
      links = [] of Tuple(String, LibTreeSitter::TSNode)
      while ctx.grammar.type(node) == "call_expression"
        function = TreeSitter.field(node, ctx.grammar.function_id) || break
        break unless ctx.grammar.type(function) == "member_expression"
        property = TreeSitter.field(function, ctx.grammar.property_id) || break
        links << {text(property, ctx), node}
        object = TreeSitter.field(function, ctx.grammar.object_id) || break
        node = ctx.grammar.unwrap(object)
      end
      links
    end

    # --- Effect HttpApi ----------------------------------------------------

    def effect(source : String, path : String = "") : Array(Route)
      return [] of Route unless source.includes?("HttpApiEndpoint")
      routes = EffectLiterals.new(source).read if source.includes?("HttpApiGroup")
      routes ||= extract(source, path, effect: true) { |node, ctx| effect_routes(node, ctx) }
      routes.each { |route| route.finish if route.is_a?(EffectRoute) }
      routes
    end

    # A schema or annotation may contain thousands of non-call nodes.
    # Share one output array until a call needs its own chain state.
    private def effect_children(node, ctx, routes = [] of Route) : Array(Route)
      TreeSitter.each_named_child(node) do |child|
        kind = ctx.grammar.type(child)
        if kind == "call_expression"
          routes.concat(effect_routes(child, ctx))
        else
          ctx.nested_effect = true if ctx.scope?(kind)
          effect_children(child, ctx, routes) unless LibTreeSitter.ts_node_named_child_count(child) == 0
        end
      end
      routes
    end

    # `.prefix(p)` applies to the endpoints already added to its receiver,
    # matching `HttpApiGroup.prefix` / `HttpApi.prefix`; `.add(Group)`
    # resolves a group declared elsewhere in the file.
    private def effect_routes(node : LibTreeSitter::TSNode, ctx : Context) : Array(Route)
      kind = ctx.grammar.type(node)
      unless kind == "call_expression"
        # Top-level chains never cross a lexical scope. Defer the full
        # shadow index until a nested use actually needs a lookup.
        ctx.nested_effect = true if ctx.scope?(kind)
        return effect_children(node, ctx)
      end

      function = TreeSitter.field(node, ctx.grammar.function_id) || return [] of Route
      args = TreeSitter.field(node, ctx.grammar.arguments_id)

      # HttpApiEndpoint.get("remove")`/users/${idParam}`
      if args && ctx.grammar.type(args) == "template_string" && (endpoint = effect_endpoint(function, ctx))
        route = EffectRoute.new(endpoint[0], "", endpoint[1])
        route.path = template_path(args, ctx, route) || return [] of Route
        return [route] of Route
      end

      # Aliased, computed and curried constructors have no member chain
      # of their own. Resolve them before falling back to argument traversal.
      if ctx.grammar.type(function) != "member_expression" && (endpoint = effect_endpoint(node, ctx))
        route = effect_route(node, endpoint, ctx) || return [] of Route
        return [route] of Route
      end

      links = chain_links(node, ctx)
      return effect_children(node, ctx) if links.empty?

      # Innermost link first, iteratively: a generated chain thousands of
      # links long must not recurse once per link.
      head = receiver(links.last[1], ctx)
      routes = head ? effect_operand(head, ctx) : [] of Route
      # A foreign registry may also have .add and .prefix. Its arguments
      # can contain endpoints, but the registry does not own their paths.
      builder = !routes.empty? || (head && effect_builder?(head, links.last[0], ctx))
      links.reverse_each do |property, call|
        # Group links such as `.add` cannot be endpoint verbs. Their
        # receivers include the preceding chain, so skip that inspection.
        if EFFECT_VERBS.has_key?(property) && (endpoint = effect_endpoint(call, ctx))
          effect_route(call, endpoint, ctx).try { |route| routes << route }
          builder = true
          next
        end

        if builder && property.in?("add", "addHttpApi")
          each_arg(call, ctx) { |arg| append_effect_operand(routes, arg, ctx) }
          next
        end

        if builder && property == "prefix" && (prefix = first_arg(call, ctx).try { |arg| string_value(arg, ctx) })
          routes.each { |route| route.path = effect_prefix(prefix, route.path) }
        elsif builder && !routes.empty? && (type = EFFECT_FIELDS[property]?) && (schema = first_arg(call, ctx))
          fields = effect_input_fields(schema, ctx)
          routes.each { |route| route.as(EffectRoute).set_input(type, fields) }
        else
          each_arg(call, ctx) { |arg| routes.concat(effect_routes(arg, ctx)) }
        end
      end
      routes
    end

    private def effect_builder?(head, property, ctx) : Bool
      if property == "make"
        return effect_module?(head, "HttpApiGroup", ctx) || effect_module?(head, "HttpApi", ctx)
      end
      # A named, empty group has no routes yet to establish ownership.
      return false unless property.in?("add", "addHttpApi") && ctx.grammar.type(head) == "identifier"
      decl = ctx.visible_decl(head, text(head, ctx)) || return false
      if ctx.grammar.type(decl).in?("class_declaration", "abstract_class_declaration")
        decl = superclass_value(decl) || return false
      else
        decl = static_value(head, ctx) || return false
      end
      MAX_ALIAS_DEPTH.times do
        case call_property(decl, ctx)
        when "make"
          mod = receiver(decl, ctx) || return false
          return effect_module?(mod, "HttpApiGroup", ctx) || effect_module?(mod, "HttpApi", ctx)
        when "annotate", "annotateContext", "prefix", "middleware", "addError"
          decl = receiver(decl, ctx) || return false
        else
          return false
        end
      end
      false
    end

    # Most .add arguments are plain endpoints. Append them directly
    # without constructing a chain, a one-element array and a copy.
    private def append_effect_operand(routes, arg, ctx, depth = 0)
      if ctx.grammar.type(arg) == "spread_element"
        if expr = TreeSitter.first_named_arg(arg)
          routes.concat(effect_spread(ctx.grammar.unwrap(expr), ctx, depth))
        end
      elsif endpoint = effect_endpoint(arg, ctx)
        effect_route(arg, endpoint, ctx).try { |route| routes << route }
      else
        routes.concat(effect_operand(arg, ctx))
      end
    end

    # Only a spread expands a tuple. Resolving each named declaration
    # through the shared context suppresses stale unmounted copies and
    # enforces the same cycle and work limits as named groups.
    private def effect_spread(node, ctx, depth) : Array(Route)
      return [] of Route if depth >= MAX_ALIAS_DEPTH
      case ctx.grammar.type(node)
      when "identifier"
        # Verify the target before marking any declarations as used.
        target = static_value(node, ctx) || return [] of Route
        return [] of Route unless ctx.grammar.type(target) == "array"
        ctx.resolve(node) { |value| effect_spread(value, ctx, depth + 1) }
      when "array"
        routes = [] of Route
        TreeSitter.each_named_arg(node) do |item|
          append_effect_operand(routes, ctx.grammar.unwrap(item), ctx, depth + 1)
        end
        routes
      else
        [] of Route
      end
    end

    # A group named elsewhere in the file: `.add(UsersGroup)`, `AdminGroup.prefix("/admin")`.
    private def effect_operand(node : LibTreeSitter::TSNode, ctx : Context, depth = 0) : Array(Route)
      return effect_routes(node, ctx) unless ctx.grammar.type(node) == "identifier"
      return [] of Route if depth >= MAX_ALIAS_DEPTH
      name = text(node, ctx)
      decl = ctx.decls[name]? || return [] of Route
      kind = ctx.grammar.type(decl)
      # Container objects are not groups. Keep any endpoints inside
      # them at their own declaration instead of moving them with .add.
      return [] of Route unless kind.in?("class_declaration", "abstract_class_declaration") ||
                                (ctx.constants.includes?(name) && kind.in?("identifier", "call_expression"))
      if kind == "call_expression" && (function = TreeSitter.field(decl, ctx.grammar.function_id))
        # Passing an endpoint to an arbitrary function does not make
        # that function's result an endpoint or a group.
        return [] of Route if ctx.grammar.type(function) == "identifier" && !effect_verb(function, ctx)
      end
      ctx.resolve(node) do |value|
        if ctx.grammar.type(value) == "identifier"
          effect_operand(value, ctx, depth + 1)
        else
          effect_routes(value, ctx)
        end
      end
    end

    private def effect_module?(node, expected, ctx, depth = 0) : Bool
      return false if depth > MAX_ALIAS_DEPTH
      case ctx.grammar.type(node)
      when "identifier"
        # Reuse the canonical name on hot paths. Binding and shadow
        # checks still run for every match, including negative imports.
        start = LibTreeSitter.ts_node_start_byte(node).to_i
        length = LibTreeSitter.ts_node_end_byte(node).to_i - start
        name = if length == expected.bytesize && ctx.source.to_slice[start, length] == expected.to_slice
                 expected
               else
                 ctx.source.byte_slice(start, length)
               end
        if ctx.decls.has_key?(name)
          decl = ctx.static_decl(node) || return false
          return effect_module?(decl, expected, ctx, depth + 1)
        end
        return false unless ctx.effect_bindings.try(&.[name]) == expected
        !ctx.nested_effect? || !ctx.shadowed?(node, name)
      when "member_expression"
        property = TreeSitter.field(node, ctx.grammar.property_id) || return false
        return false unless text(property, ctx) == expected
        object = TreeSitter.field(node, ctx.grammar.object_id) || return false
        # The effect namespace exports Schema and Struct, but does
        # not own the endpoint and group constructors.
        root = expected.in?("Schema", "Struct") ? "effect" : "*"
        effect_module?(ctx.grammar.unwrap(object), root, ctx, depth + 1)
      when "call_expression"
        from = effect_require_source(node, ctx) || return false
        return EffectBindings::ROOTS.includes?(from) if expected == "*"
        return from.in?("effect", "@effect/schema") if expected == "effect"
        return from.in?("effect/Schema", "@effect/schema/Schema") if expected == "Schema"
        return from == "effect/Struct" if expected == "Struct"
        root, _, mod = from.rpartition('/')
        EffectBindings::ROOTS.includes?(root) && mod == expected
      else
        false
      end
    end

    private def effect_require_source(node, ctx) : String?
      return unless ctx.grammar.type(node) == "call_expression"
      function = TreeSitter.field(node, ctx.grammar.function_id) || return
      return unless ctx.grammar.type(function) == "identifier" && text(function, ctx) == "require"
      return if ctx.decls.has_key?("require") || ctx.effect_bindings.try(&.["require"])
      return if ctx.nested_effect? && ctx.shadowed?(function, "require")
      arg = first_arg(node, ctx) || return
      TreeSitter.decode_string_literal(arg, ctx.source) if ctx.grammar.type(arg) == "string"
    end

    private def effect_endpoint(call : LibTreeSitter::TSNode, ctx : Context) : Tuple(String, Int32)?
      return unless ctx.grammar.type(call) == "call_expression"
      function = TreeSitter.field(call, ctx.grammar.function_id) || return
      function = ctx.grammar.unwrap(function)
      method = effect_verb(function, ctx) || return
      # The location belongs to the use of the verb, even through aliases.
      location = TreeSitter.field(function, ctx.grammar.property_id) || TreeSitter.field(function, "index") || function
      {method, TreeSitter.node_start_row(location) + 1}
    end

    private def effect_verb(function, ctx, depth = 0) : String?
      return if depth > MAX_ALIAS_DEPTH
      case ctx.grammar.type(function)
      when "identifier"
        name = text(function, ctx)
        if ctx.constants.includes?(name)
          value = ctx.static_decl(function) || return
          return effect_verb(value, ctx, depth + 1)
        end
        bindings = ctx.effect_bindings || return
        return unless bindings.members.has_key?(name) || bindings.verbs.has_key?(name)
        return if ctx.nested_effect? && ctx.shadowed?(function, name)
        if member = bindings.members[name]?
          return EFFECT_VERBS[member[0]]? if effect_module?(member[1], "HttpApiEndpoint", ctx)
        end
        bindings.verbs[name]?
      when "member_expression", "subscript_expression"
        if prop = TreeSitter.field(function, ctx.grammar.property_id)
          name = text(prop, ctx)
        else
          index = TreeSitter.field(function, "index") || return
          name = string_value(index, ctx) || return
        end
        method = EFFECT_VERBS[name]? || return
        object = TreeSitter.field(function, ctx.grammar.object_id) || return
        method if effect_module?(ctx.grammar.unwrap(object), "HttpApiEndpoint", ctx)
      when "call_expression"
        return unless call_property(function, ctx) == "make"
        object = receiver(function, ctx) || return
        return unless effect_module?(object, "HttpApiEndpoint", ctx)
        method = first_arg(function, ctx).try { |arg| string_value(arg, ctx) } || return
        method if EFFECT_VERBS.has_value?(method) || method == "TRACE"
      end
    end

    # `/users/${idParam}` with `idParam = HttpApiSchema.param("id", ...)`
    # becomes `/users/:id`.
    private def template_path(template : LibTreeSitter::TSNode, ctx : Context, route : Route) : String?
      index = 0
      String.build do |io|
        TreeSitter.each_named_child(template) do |part|
          if ctx.grammar.type(part) == "template_substitution"
            expr = TreeSitter.first_named_arg(part) || return
            name = effect_param(ctx.grammar.unwrap(expr), ctx, index) || return
            # The generic URL reader accepts identifier-shaped names.
            # Effect also assigns numeric slots to unnamed schemas.
            if name[0]?.try(&.ascii_number?)
              route.params << {name.rchop('?'), "path"}
            end
            io << ':' << name
            index += 1
          else
            io << TreeSitter.unescape(text(part, ctx))
          end
          return if io.bytesize > MAX_EXPANDED_STRING_BYTES
        end
      end
    end

    private def effect_param(expr, ctx, index, depth = 0) : String?
      return if depth > MAX_ALIAS_DEPTH
      case ctx.grammar.type(expr)
      when "identifier"
        name = text(expr, ctx)
        if ctx.decls.has_key?(name)
          decl = ctx.static_decl(expr) || return
          return effect_param(decl, ctx, index, depth + 1)
        end
        # Keep external parameter names unless the binding is a known
        # Effect export. Primitive schemas use their position instead.
        bindings = ctx.effect_bindings || return
        return name unless bindings.operations.has_key?(name) || bindings.members.has_key?(name)
        return index.to_s if EffectBindings::PATH_SCHEMAS.includes?(effect_member(expr, "Schema", ctx))
      when "member_expression"
        return index.to_s if EffectBindings::PATH_SCHEMAS.includes?(effect_member(expr, "Schema", ctx))
      when "call_expression"
        return "#{index}?" if optional_effect_schema?(expr, ctx)
        return unless effect_operation(expr, "HttpApiSchema", ctx) == "param"
        name = first_arg(expr, ctx).try { |arg| string_value(arg, ctx) } || return
        schema = second_arg(expr, ctx) || return
        resolved = static_value(schema, ctx)
        return resolved && optional_effect_schema?(resolved, ctx) ? "#{name}?" : name
      end
      nil
    end

    private def optional_effect_schema?(node, ctx) : Bool
      effect_operation(node, "Schema", ctx) == "optional" && !first_arg(node, ctx).nil?
    end

    # --- @hono/zod-openapi -------------------------------------------------

    HONO_OPENAPI_FIELDS = {"query" => "query", "headers" => "header", "cookies" => "cookie"}

    private def hono_descriptor(obj : LibTreeSitter::TSNode, line : Int32, ctx : Context) : HonoDescriptor?
      method = object_string(obj, "method", ctx)
      path = object_string(obj, "path", ctx)
      return unless method && path
      route = Route.new(method.upcase, path, line)
      middleware = ""
      each_pair(obj, ctx) do |key, field|
        middleware = text(field, ctx) if key == "middleware"
        next unless key == "request" && TreeSitter.node_type(field) == "object"
        each_pair(field, ctx) do |part, value|
          if type = HONO_OPENAPI_FIELDS[part]?
            route.add_fields(schema_fields(value, ctx), type)
          elsif part == "body"
            route.add_fields(body_schema_fields(value, ctx), "json")
          end
        end
      end
      HonoDescriptor.new(route, middleware)
    end

    private def create_route_call?(node : LibTreeSitter::TSNode, ctx : HonoContext) : Bool
      return false unless TreeSitter.node_type(node) == "call_expression"
      function = TreeSitter.field(node, "function") || return false
      return call_property(node, ctx) == "createRoute" unless TreeSitter.node_type(function) == "identifier"
      name = text(function, ctx)
      if imported = ctx.file.imports[name]?
        return imported == {"@hono/zod-openapi", "createRoute"}
      end
      name == "createRoute"
    end

    # `body: { content: { 'application/json': { schema } } }`, or a helper
    # that takes the schema first (`jsonContentRequired(schema, '...')`).
    private def body_schema_fields(value : LibTreeSitter::TSNode, ctx : Context) : Array(String)
      fields = [] of String
      case TreeSitter.node_type(value)
      when "object"
        each_pair(value, ctx) do |key, child|
          if key == "schema"
            fields.concat(schema_fields(child, ctx))
          elsif TreeSitter.node_type(child).in?("object", "call_expression")
            fields.concat(body_schema_fields(child, ctx))
          end
        end
      when "call_expression"
        first_arg(value, ctx).try { |arg| fields.concat(schema_fields(arg, ctx)) }
      end
      fields.uniq
    end

    # --- shared ------------------------------------------------------------

    # Parses `source` and hands each top-level declaration to `collect`.
    # A declaration another router resolved is dropped from the result, so
    # it is reported once, under the outer router's prefix.
    private def extract(source : String, path : String, *, effect = false, file : EffectFile? = nil, &collect : LibTreeSitter::TSNode, Context -> Array(Route)) : Array(Route)
      result = [] of Route
      return result if source.empty?

      TreeSitter.parse_js_family(source, path) do |root|
        ctx = Context.new(source, root, path)
        ctx.effect_bindings = EffectBindings.new(source, file) if effect
        exports = file.try(&.direct)
        roots = [] of Tuple(String?, LibTreeSitter::TSNode)
        each_top_level(root, ctx, exports) do |name, node|
          ctx.decls[name] = node if name
          roots << {name, node}
        end
        effect_mounts(file, ctx) if file
        # Outer routers are usually declared after the parts they compose,
        # so walking last-to-first lets a sub-router consumed by a later
        # root be skipped instead of walked again; output keeps source order.
        per_root = roots.reverse.map do |name, node|
          {name, name && ctx.used.includes?(name) ? [] of Route : collect.call(node, ctx)}
        end
        per_root.reverse_each do |name, routes|
          next if routes.empty? || (name && ctx.used.includes?(name))
          if file
            file.roots << {effect_group_name(name, exports, ctx), routes}
          else
            result.concat(routes)
          end
        end
      end
      result
    end

    private def each_top_level(root : LibTreeSitter::TSNode, ctx : Context, exports : Set(String)? = nil, &)
      TreeSitter.each_named_child(root) do |stmt|
        exported = false
        if TreeSitter.node_type(stmt) == "export_statement"
          exported = exports && !LibTreeSitter.ts_node_child_count(stmt).times.any? { |i| TreeSitter.node_type(LibTreeSitter.ts_node_child(stmt, i)) == "default" }
          declaration = TreeSitter.field(stmt, "declaration")
          if !declaration && (file = ctx.effect_bindings.try(&.file))
            file.forwards = true
          end
          stmt = declaration || TreeSitter.field(stmt, "value") || stmt
        end
        ctx.effect_bindings.try(&.record(stmt))
        case TreeSitter.node_type(stmt)
        when "lexical_declaration", "variable_declaration"
          TreeSitter.each_named_child(stmt) do |declarator|
            name = TreeSitter.field(declarator, "name")
            value = TreeSitter.field(declarator, "value")
            next unless name && value
            key = nil
            if TreeSitter.node_type(name) == "identifier"
              key = text(name, ctx)
              exports << key if exports && exported
              ctx.constants << key if ctx.source.byte_slice(LibTreeSitter.ts_node_start_byte(stmt).to_i, 5) == "const"
            elsif (bindings = ctx.effect_bindings) && TreeSitter.node_type(name) == "object_pattern"
              immutable = ctx.source.byte_slice(LibTreeSitter.ts_node_start_byte(stmt).to_i, 5) == "const"
              origin = ctx.grammar.unwrap(value) if immutable
              bindings.destructure(name, origin.try { |expr| effect_require_source(expr, ctx) }, origin)
            end
            yield key, TreeSitter.unwrap_expression(value)
          end
        when "class_declaration", "abstract_class_declaration"
          key = TreeSitter.field(stmt, "name").try { |n| text(n, ctx) }
          exports << key if exports && exported && key
          yield key, stmt
        when "function_declaration", "generator_function_declaration", "enum_declaration"
          if exports && exported && (id = TreeSitter.field(stmt, "name"))
            exports << text(id, ctx)
          end
          yield nil, stmt
        else
          yield nil, stmt
        end
      end
    end

    # Field names of a `z.object({...})` / `Schema.Struct({...})` schema,
    # looking through modifier chains (`.strict()`, `.optional()`),
    # `.extend` / `.merge` / `.and` / `.omit` / `.pick`, Effect schema
    # classes and same-file schema constants.
    private def schema_fields(node : LibTreeSitter::TSNode, ctx : Context, depth : Int32 = 0) : Array(String)
      # A shape can reference other schemas and return to a spread.
      # Share one work budget across both kinds of edges.
      ctx.schema_visits = 0 if depth == 0
      return [] of String unless ctx.visit_schema?(depth)
      node = ctx.grammar.unwrap(node)
      unless ctx.grammar.type(node).in?("identifier", "shorthand_property_identifier")
        return read_schema_fields(node, ctx, depth)
      end

      # Cache shared declarations, not every inline schema and reference.
      # Copies keep a caller's merge/pick from changing another route.
      name = text(node, ctx)
      decl = ctx.visible_decl(node, name) || return [] of String
      if !ctx.constants.includes?(name) && !ctx.grammar.type(decl).in?("class_declaration", "abstract_class_declaration")
        return [] of String
      end
      if cached = ctx.schema_cache[decl.id]?
        return cached.dup
      end
      unless ctx.active_schemas.add?(decl.id)
        ctx.schema_cutoffs += 1
        return [] of String
      end
      cutoffs = ctx.schema_cutoffs

      begin
        # Inline names are deduplicated when added to a route. Compact
        # shared declarations before caching to bound repeated merges.
        fields = schema_fields(decl, ctx, depth + 1).uniq!
        # A result truncated by depth or a cycle is context-dependent.
        ctx.schema_cache[decl.id] = fields.dup if cutoffs == ctx.schema_cutoffs
        fields
      ensure
        ctx.active_schemas.delete(decl.id)
      end
    end

    private def superclass_value(node : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      # TypeScript wraps the superclass in an extends clause. JavaScript
      # puts the expression directly under the class heritage.
      TreeSitter.each_named_child(node) do |child|
        next unless TreeSitter.node_type(child) == "class_heritage"
        expr = TreeSitter.first_named_arg(child) || return
        return TreeSitter.node_type(expr) == "extends_clause" ? TreeSitter.field(expr, "value") : expr
      end
      nil
    end

    private def read_schema_fields(node : LibTreeSitter::TSNode, ctx : Context, depth : Int32) : Array(String)
      fields = [] of String
      case TreeSitter.node_type(node)
      when "object"
        if ctx.effect_bindings.try(&.from_key?)
          return effect_shape(node, ctx, depth).try(&.values.compact) || fields
        end
        each_property(node, ctx, keys_only: true) do |key, value|
          if key
            fields << key
          elsif spread = static_value(value, ctx)
            case TreeSitter.node_type(spread)
            when "object"
              fields.concat(schema_fields(value, ctx, depth + 1))
            when "member_expression"
              fields.concat(schema_fields(spread, ctx, depth + 1))
            end
          end
        end
      when "member_expression"
        if ctx.effect_bindings
          return effect_shape(node, ctx, depth).try(&.values.compact) || fields
        end
        # Only the shape of an object schema contributes fields. An
        # arbitrary object with a property named shape is not a schema.
        if (prop = TreeSitter.field(node, "property")) && text(prop, ctx) == "shape" &&
           (object = TreeSitter.field(node, "object")) && object_schema?(object, ctx)
          fields = schema_fields(object, ctx, depth + 1)
        end
      when "class_declaration", "abstract_class_declaration"
        superclass_value(node).try { |expr| fields = schema_fields(expr, ctx, depth + 1) }
      when "call_expression"
        property = ctx.effect_bindings ? effect_schema_property(node, ctx) : call_property(node, ctx)
        arg = first_arg(node, ctx)
        function = TreeSitter.field(node, "function")
        if ctx.effect_bindings && !property.in?("Struct", "Union")
          if shape = effect_call_shape(node, ctx, depth, property)
            return shape.values.compact
          end
          return fields if property == "extend"
        end
        if property && SCHEMA_OBJECT_CALLS.includes?(property)
          fields = schema_fields(arg, ctx, depth + 1) if arg
        elsif !ctx.effect_bindings && function && (curried = call_property(function, ctx)) && SCHEMA_CLASS_CALLS.includes?(curried)
          fields = schema_fields(arg, ctx, depth + 1) if arg
        elsif property.in?("union", "discriminatedUnion")
          tuple = property == "discriminatedUnion" ? second_arg(node, ctx) : arg
          alternatives = tuple.try { |value| static_value(value, ctx) }
          if alternatives && TreeSitter.node_type(alternatives) == "array"
            TreeSitter.each_named_arg(alternatives) { |item| fields.concat(schema_fields(item, ctx, depth + 1)) }
          end
        elsif property == "Union" && ctx.effect_bindings && arg && (members = static_value(arg, ctx)) && ctx.grammar.type(members) == "array"
          # Effect 4 takes a tuple and optional metadata. Effect 3 takes
          # variadic members, handled below.
          TreeSitter.each_named_arg(members) { |item| fields.concat(schema_fields(item, ctx, depth + 1)) }
        elsif property.in?("intersection", "Union")
          each_arg(node, ctx) { |item| fields.concat(schema_fields(item, ctx, depth + 1)) }
        elsif property
          fields = receiver(node, ctx).try { |object| schema_fields(object, ctx, depth + 1) } || fields
          if arg && SCHEMA_MERGE_CALLS.includes?(property)
            fields.concat(schema_fields(arg, ctx, depth + 1))
          elsif arg && property.in?("omit", "pick") && (mask = object_node(arg, ctx))
            selected = {} of String => Bool
            each_pair(mask, ctx) do |key, value|
              flag = static_value(value, ctx)
              selected[key] = !!(flag && TreeSitter.node_type(flag) == "true")
            end
            fields = property == "omit" ? fields.reject { |key| selected[key]? == true } : fields.select { |key| selected[key]? == true }
          end
        end
      end
      fields
    end

    # Follow shape-preserving Zod operations back to an object schema.
    # An unrelated builder may also expose a property named shape.
    private def object_schema?(node : LibTreeSitter::TSNode, ctx : Context) : Bool
      MAX_ALIAS_DEPTH.times do
        call = static_value(node, ctx) || return false
        property = call_property(call, ctx) || return false
        return true if property.in?("object", "strictObject", "looseObject")
        return false unless property.in?("extend", "safeExtend", "merge", "pick", "omit", "partial", "required", "passthrough", "strip", "strict", "loose", "catchall", "describe")
        node = receiver(call, ctx) || return false
      end
      false
    end

    # Follow immutable aliases for literal masks, tuples and router entries.
    private def static_value(node : LibTreeSitter::TSNode, ctx : Context, consume : Bool = false) : LibTreeSitter::TSNode?
      (MAX_ALIAS_DEPTH + 1).times do
        node = TreeSitter.unwrap_expression(node)
        return node unless TreeSitter.node_type(node).in?("identifier", "shorthand_property_identifier")
        decl = ctx.static_decl(node) || return
        ctx.used << text(node, ctx) if consume
        node = decl
      end
      nil
    end

    # Resolve only bounded same-file object aliases. Dynamic values stay
    # unresolved rather than becoming synthetic route or schema keys.
    private def object_node(node : LibTreeSitter::TSNode, ctx : Context, depth : Int32 = 0, consume : Bool = false) : LibTreeSitter::TSNode?
      return if depth > MAX_ALIAS_DEPTH
      node = TreeSitter.unwrap_expression(node)
      return node if TreeSitter.node_type(node) == "object"
      if TreeSitter.node_type(node) == "identifier"
        if (decl = ctx.static_decl(node)) && (object = object_node(decl, ctx, depth + 1, consume))
          ctx.used << text(node, ctx) if consume
          object
        end
      end
    end

    private def each_pair(obj : LibTreeSitter::TSNode, ctx : Context, depth : Int32 = 0, &block : String, LibTreeSitter::TSNode ->)
      return if depth > MAX_ALIAS_DEPTH
      previous_visits = ctx.spread_visits
      ctx.spread_visits = 0 if depth == 0
      begin
        ctx.spread_visits += 1
        return if ctx.spread_visits > MAX_RESOLVES
        read_pairs(obj, ctx, depth, &block)
      ensure
        # A yielded schema/route may start its own property lookup.
        ctx.spread_visits = previous_visits if depth == 0
      end
    end

    # Flatten only router spreads. A router call carries its own prefix,
    # while an object contributes entries at the current mount. Keep the
    # winning value and mount together until all overrides are known.
    private alias RouterEntries = Hash(String, Tuple(LibTreeSitter::TSNode, String))

    private def router_routes(obj, prefix, ctx, kind, & : LibTreeSitter::TSNode, String -> Array(Route)) : Array(Route)
      routes = [] of Route
      ctx.with_router(obj) do
        entries = RouterEntries.new
        collect_entries(obj, prefix, ctx, kind, entries, 0)
        entries.each_value { |entry, mount| routes.concat(yield entry, mount) }
      end
      routes
    end

    private def collect_entries(obj, prefix, ctx, kind, entries, depth : Int32) : Nil
      return if depth > MAX_ALIAS_DEPTH || (ctx.spread_visits += 1) > MAX_RESOLVES
      each_property(obj, ctx) do |key, value|
        if key
          # A replaced reference still belongs to this router. Leaving
          # it unused would emit the discarded procedure as a file root.
          if old = entries[key]?
            static_value(old[0], ctx, consume: true)
          end
          entries[key] = {value, prefix}
        elsif spread = static_value(value, ctx, consume: true)
          case TreeSitter.node_type(spread)
          when "object"
            collect_entries(spread, prefix, ctx, kind, entries, depth + 1)
          when "call_expression"
            if kind == :ts_rest
              if nested = router_call_object(spread, ctx)
                collect_entries(nested, ts_rest_prefix(spread, prefix, ctx), ctx, kind, entries, depth + 1)
              end
            else
              links = chain_links(spread, ctx)
              router = links.find { |link| link[0] == "router" } || next
              arg = first_arg(router[1], ctx) || next
              nested = object_node(arg, ctx, consume: true) || next
              collect_entries(nested, orpc_prefix(links, prefix, ctx), ctx, kind, entries, depth + 1)
            end
          end
        end
      end
    end

    private def read_pairs(obj : LibTreeSitter::TSNode, ctx : Context, depth : Int32, &block : String, LibTreeSitter::TSNode ->)
      each_property(obj, ctx) do |key, value|
        if key
          yield key, value
        elsif spread = object_node(value, ctx)
          each_pair(spread, ctx, depth + 1, &block)
        end
      end
    end

    # A nil key denotes a spread. A computed key we cannot evaluate is
    # skipped and must never be expanded as a spread.
    private def each_property(obj, ctx, *, keys_only = false, &)
      TreeSitter.each_named_child(obj) do |pair|
        type = ctx.grammar.type(pair)
        case type
        when "pair", "method_definition"
          # Hapi also accepts `handler(req, h) { ... }`.
          method = type == "method_definition"
          key = method ? TreeSitter.field(pair, "name") : TreeSitter.field(pair, ctx.grammar.key_id)
          next unless key
          name = case ctx.grammar.type(key)
                 when "computed_property_name"
                   TreeSitter.first_named_arg(key).try { |expr| string_value(expr, ctx) }
                 when "string" then string_value(key, ctx)
                 else               text(key, ctx)
                 end
          next unless name
          if keys_only || method
            yield name, pair
          elsif value = TreeSitter.field(pair, ctx.grammar.value_id)
            yield name, ctx.grammar.unwrap(value)
          end
        when "shorthand_property_identifier"
          yield text(pair, ctx), pair
        when "spread_element"
          TreeSitter.first_named_arg(pair).try { |expr| yield nil, expr }
        end
      end
    end

    private def properties(obj : LibTreeSitter::TSNode, ctx : Context)
      props = {} of String => LibTreeSitter::TSNode
      each_pair(obj, ctx) { |key, field| props[key] = field }
      props
    end

    private def object_string(obj : LibTreeSitter::TSNode?, key : String, ctx : Context) : String?
      return unless obj && TreeSitter.node_type(obj) == "object"
      result = nil.as(String?)
      each_pair(obj, ctx) { |name, value| result = string_value(value, ctx) if name == key }
      result
    end

    # A quoted literal, or a backtick one whose `${NAME}` substitutions
    # name same-file string constants (`path: `${BASE}/posts``).
    private def string_value(node : LibTreeSitter::TSNode, ctx : Context, depth : Int32 = 0) : String?
      return if depth > MAX_ALIAS_DEPTH
      node = ctx.grammar.unwrap(node)
      case ctx.grammar.type(node)
      when "string"
        start = LibTreeSitter.ts_node_start_byte(node).to_i
        length = LibTreeSitter.ts_node_end_byte(node).to_i - start
        TreeSitter.unescape(ctx.source.byte_slice(start + 1, length - 2)) if length >= 2
      when "identifier", "shorthand_property_identifier"
        ctx.static_decl(node).try { |decl| string_value(decl, ctx, depth + 1) }
      when "binary_expression"
        operator = TreeSitter.field(node, "operator")
        return unless operator && text(operator, ctx) == "+"
        left = TreeSitter.field(node, "left").try { |part| string_value(part, ctx, depth + 1) }
        right = TreeSitter.field(node, "right").try { |part| string_value(part, ctx, depth + 1) }
        return unless left && right && left.bytesize + right.bytesize <= MAX_EXPANDED_STRING_BYTES
        left + right
      when "template_string"
        String.build do |io|
          bytes = 0
          TreeSitter.each_named_child(node) do |part|
            value = if TreeSitter.node_type(part) == "template_substitution"
                      expr = TreeSitter.first_named_arg(part) || return
                      string_value(expr, ctx, depth + 1) || return
                    else
                      TreeSitter.unescape(text(part, ctx))
                    end
            bytes += value.bytesize
            return if bytes > MAX_EXPANDED_STRING_BYTES
            io << value
          end
        end
      end
    end

    # `x.name(...)` → "name".
    private def call_property(node : LibTreeSitter::TSNode, ctx : Context) : String?
      return unless ctx.grammar.type(node) == "call_expression"
      function = TreeSitter.field(node, ctx.grammar.function_id)
      return unless function && ctx.grammar.type(function) == "member_expression"
      TreeSitter.field(function, ctx.grammar.property_id).try { |p| text(p, ctx) }
    end

    # `a.b(...)` → `a`.
    private def receiver(call : LibTreeSitter::TSNode, ctx : Context) : LibTreeSitter::TSNode?
      TreeSitter.field(call, ctx.grammar.function_id).try { |function| TreeSitter.field(function, ctx.grammar.object_id) }.try { |object| ctx.grammar.unwrap(object) }
    end

    private def first_arg(call : LibTreeSitter::TSNode, ctx : Context) : LibTreeSitter::TSNode?
      TreeSitter.field(call, ctx.grammar.arguments_id).try { |args| nth_arg(args, 0, ctx) }
    end

    private def second_arg(call : LibTreeSitter::TSNode, ctx : Context) : LibTreeSitter::TSNode?
      TreeSitter.field(call, ctx.grammar.arguments_id).try { |args| nth_arg(args, 1, ctx) }
    end

    private def nth_arg(args : LibTreeSitter::TSNode, n : Int32, ctx : Context) : LibTreeSitter::TSNode?
      return unless ctx.grammar.type(args) == "arguments"
      i = 0
      TreeSitter.each_named_child(args) do |arg|
        next if ctx.grammar.type(arg).ends_with?("comment")
        return ctx.grammar.unwrap(arg) if i == n
        i += 1
      end
      nil
    end

    private def each_arg(call : LibTreeSitter::TSNode, ctx : Context, &)
      args = TreeSitter.field(call, ctx.grammar.arguments_id)
      return unless args && ctx.grammar.type(args) == "arguments"
      TreeSitter.each_named_child(args) do |arg|
        yield ctx.grammar.unwrap(arg) unless ctx.grammar.type(arg).ends_with?("comment")
      end
    end

    private def descend(node : LibTreeSitter::TSNode, & : LibTreeSitter::TSNode -> Array(Route)) : Array(Route)
      routes = [] of Route
      TreeSitter.each_named_child(node) { |child| routes.concat(yield child) }
      routes
    end

    private def text(node : LibTreeSitter::TSNode, ctx : Context) : String
      TreeSitter.node_text(node, ctx.source)
    end
  end
end

require "./hono_openapi"
require "./ts_effect_bindings"
require "./ts_effect_literals"
require "./ts_effect_inputs"
require "./ts_effect_fields"
require "./ts_effect_project"
require "./ts_effect_exports"
