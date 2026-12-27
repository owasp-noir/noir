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
  # Imported sub-routers keep their own prefixes because resolution stays within one file.
  module TSContractExtractor
    extend self

    class Route
      property path : String
      getter method : String
      # 1-based.
      getter line : Int32
      # {name, param_type}
      getter params = [] of Tuple(String, String)

      def initialize(@method : String, @path : String, @line : Int32)
      end

      def add_fields(names : Array(String), type : String)
        return if names.empty?
        seen = @params.to_set
        path_names = type.in?("query", "json") ? path_param_names : nil
        names.each do |name|
          next if path_names && path_names.includes?(name)
          param = {name, type}
          @params << param if seen.add?(param)
        end
      end

      private def path_param_names : Set(String)
        @path.split('/').compact_map do |segment|
          if segment.starts_with?(':')
            segment[1..]
          elsif segment.starts_with?('{') && segment.ends_with?('}')
            segment[1..-2]
          end
        end.to_set
      end
    end

    MAX_RESOLVES              = 10_000
    MAX_EXPANDED_STRING_BYTES = 65_536

    private class Context
      FUNCTION_SCOPES = {"function_declaration", "function_expression", "arrow_function", "method_definition", "generator_function_declaration", "generator_function"}
      CLASS_SCOPES    = {"class", "class_declaration", "abstract_class_declaration"}

      getter source : String
      getter decls = {} of String => LibTreeSitter::TSNode
      getter constants = Set(String).new
      getter used = Set(String).new
      getter schema_cache = {} of Pointer(Void) => Array(String)
      getter active_schemas = Set(Pointer(Void)).new
      property schema_cutoffs = 0
      property spread_visits = 0
      @active = Set(String).new
      @resolves = 0
      @scope_bindings = {} of Pointer(Void) => Set(String)

      def initialize(@source : String)
      end

      # Only immutable top-level bindings can seed literal propagation.
      # A nearer parameter or declaration hides them even when its value
      # cannot be resolved by this file-level reader.
      def static_decl(node : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
        name = TreeSitter.node_text(node, @source)
        return unless @constants.includes?(name)
        current = TreeSitter.parent(node)
        while scope = current
          type = TreeSitter.node_type(scope)
          if FUNCTION_SCOPES.includes?(type) || CLASS_SCOPES.includes?(type) || type.in?("statement_block", "switch_body", "catch_clause", "for_statement", "for_in_statement")
            names = @scope_bindings[scope.id] ||= scope_bindings(scope)
            return if names.includes?(name)
          end
          current = TreeSitter.parent(scope)
        end
        @decls[name]?
      end

      private def scope_bindings(scope : LibTreeSitter::TSNode) : Set(String)
        names = Set(String).new
        type = TreeSitter.node_type(scope)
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

      # Yields a top-level declaration's value, marking it as consumed by
      # an outer router. Re-entry on a cycle (`a = c.router({ b: a })`) is
      # skipped, and the budget stops a file whose routers each reference
      # the next one several times from re-walking exponentially.
      def resolve(name : String, & : LibTreeSitter::TSNode -> Array(Route)) : Array(Route)
        node = @decls[name]?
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
    SCHEMA_MERGE_CALLS = Set{"extend", "safeExtend", "merge", "and"}

    SCHEMA_OBJECT_CALLS = Set{"object", "strictObject", "looseObject", "Struct"}
    QUERY_METHODS       = Set{"GET", "HEAD"}
    HTTP_METHODS        = Set{"GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "CONNECT", "TRACE", "QUERY"}
    NOT_ORPC_KEYS       = {"handler", "options", "config"}
    ORPC_WILDCARD       = /\{\+(\w+)\}/
    EFFECT_VERBS        = {
      "get" => "GET", "post" => "POST", "put" => "PUT", "patch" => "PATCH",
      "del" => "DELETE", "delete" => "DELETE", "head" => "HEAD", "options" => "OPTIONS",
    }
    EFFECT_FIELDS  = {"setPayload" => "payload", "setUrlParams" => "query", "setHeaders" => "header"}
    TS_REST_FIELDS = {"body" => "json", "query" => "query", "headers" => "header"}

    # --- ts-rest -----------------------------------------------------------

    def ts_rest(source : String, path : String = "") : Array(Route)
      extract(source, path) { |node, ctx| ts_rest_routes(node, "", ctx) }
    end

    # `<x>.router({ ... }, { pathPrefix })`. The server-side
    # `s.router(contract, impl)` takes an identifier first and is skipped.
    private def ts_rest_routes(node : LibTreeSitter::TSNode, prefix : String, ctx : Context) : Array(Route)
      if obj = router_call_object(node, ctx)
        prefix = URLPath.join(prefix, object_string(second_arg(node), "pathPrefix", ctx) || "")
        return ts_rest_entries(obj, prefix, ctx)
      end
      descend(node) { |child| ts_rest_routes(child, prefix, ctx) }
    end

    private def ts_rest_entries(obj : LibTreeSitter::TSNode, prefix : String, ctx : Context) : Array(Route)
      routes = [] of Route
      each_pair(obj, ctx) { |_, value| routes.concat(ts_rest_entry(value, prefix, ctx)) }
      routes
    end

    private def ts_rest_entry(value : LibTreeSitter::TSNode, prefix : String, ctx : Context) : Array(Route)
      case TreeSitter.node_type(value)
      when "object"
        method = object_string(value, "method", ctx)
        path = object_string(value, "path", ctx)
        # A plain nested object is a sub-router too.
        return ts_rest_entries(value, prefix, ctx) unless method && path
        return [] of Route unless HTTP_METHODS.includes?(method.upcase)

        route = Route.new(method.upcase, URLPath.join(prefix, path), TreeSitter.node_start_row(value) + 1)
        each_pair(value, ctx) do |key, field_value|
          TS_REST_FIELDS[key]?.try { |type| route.add_fields(schema_fields(field_value, ctx), type) }
        end
        [route]
      when "identifier", "shorthand_property_identifier"
        ctx.resolve(text(value, ctx)) { |decl| ts_rest_entry(decl, prefix, ctx) }
      when "call_expression"
        # Nested `c.router(...)`, or the older `c.query({...})` /
        # `c.mutation({...})` wrappers around a route object.
        if router_call_object(value, ctx)
          ts_rest_routes(value, prefix, ctx)
        elsif call_property(value, ctx).in?("query", "mutation") && (arg = first_arg(value)) && TreeSitter.node_type(arg) == "object"
          ts_rest_entry(arg, prefix, ctx)
        else
          [] of Route
        end
      else
        [] of Route
      end
    end

    private def router_call_object(node : LibTreeSitter::TSNode, ctx : Context) : LibTreeSitter::TSNode?
      return unless call_property(node, ctx) == "router"
      arg = first_arg(node)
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
      if (route_call = links.find { |l| l[0] == "route" }) && (route_arg = first_arg(route_call[1])) && (config = object_node(route_arg, ctx))
        # A `handler` / `options` / `config` key is Hapi's / Fastify's
        # `server.route({...})`, not oRPC.
        if TreeSitter.node_type(config) == "object" && (path = object_string(config, "path", ctx)) && NOT_ORPC_KEYS.none? { |key| object_key?(config, key, ctx) }
          declared_method = object_string(config, "method", ctx)
          return [] of Route if !declared_method && object_key?(config, "method", ctx)
          method = (declared_method || "POST").upcase
          return [] of Route unless HTTP_METHODS.includes?(method)
          # `{+rest}` is oRPC's catch-all segment, a path param like `{id}`.
          path = path.gsub(ORPC_WILDCARD, "{\\1}")
          route = Route.new(method, URLPath.join(prefix, path), TreeSitter.call_name_row(route_call[1]) + 1)
          links.find { |l| l[0] == "input" }.try do |input|
            first_arg(input[1]).try { |schema| route.add_fields(schema_fields(schema, ctx), QUERY_METHODS.includes?(method) ? "query" : "json") }
          end
          return [route]
        end
      end

      if (router = links.find { |l| l[0] == "router" }) && (routes = first_arg(router[1]))
        links.find { |l| l[0] == "prefix" }.try do |link|
          first_arg(link[1]).try { |arg| string_value(arg, ctx).try { |p| prefix = URLPath.join(prefix, p) } }
        end
        return orpc_value(routes, prefix, ctx)
      end

      return descend(node) { |child| orpc_routes(child, prefix, ctx) } if links.empty?

      # Not a procedure: visit the chain head and each link's arguments
      # once, rather than re-reading the chain from every inner link.
      routes = [] of Route
      links.each { |link| each_arg(link[1]) { |arg| routes.concat(orpc_routes(arg, prefix, ctx)) } }
      head = receiver(links.last[1])
      head ? routes.concat(orpc_routes(head, prefix, ctx)) : routes
    end

    # A router entry: a procedure, a nested router object, or either one
    # named by a same-file declaration (`router(sub)`, `{ ...sub }`).
    private def orpc_value(value : LibTreeSitter::TSNode, prefix : String, ctx : Context) : Array(Route)
      case TreeSitter.node_type(value)
      when "identifier", "shorthand_property_identifier"
        ctx.resolve(text(value, ctx)) { |decl| orpc_value(decl, prefix, ctx) }
      when "object"
        routes = [] of Route
        each_pair(value, ctx) { |_, entry| routes.concat(orpc_value(entry, prefix, ctx)) }
        routes
      else
        orpc_routes(value, prefix, ctx)
      end
    end

    # The links of `a.b(1).c(2)` as {"c", call}, {"b", call}, outermost first.
    private def chain_links(node : LibTreeSitter::TSNode, ctx : Context) : Array(Tuple(String, LibTreeSitter::TSNode))
      links = [] of Tuple(String, LibTreeSitter::TSNode)
      while property = call_property(node, ctx)
        links << {property, node}
        node = receiver(node) || break
      end
      links
    end

    # --- Effect HttpApi ----------------------------------------------------

    def effect(source : String, path : String = "") : Array(Route)
      extract(source, path) { |node, ctx| effect_routes(node, ctx) }
    end

    # `.prefix(p)` applies to the endpoints already added to its receiver,
    # matching `HttpApiGroup.prefix` / `HttpApi.prefix`; `.add(Group)`
    # resolves a group declared elsewhere in the file.
    private def effect_routes(node : LibTreeSitter::TSNode, ctx : Context) : Array(Route)
      return descend(node) { |child| effect_routes(child, ctx) } unless TreeSitter.node_type(node) == "call_expression"

      function = TreeSitter.field(node, "function") || return [] of Route
      args = TreeSitter.field(node, "arguments")

      # HttpApiEndpoint.get("remove")`/users/${idParam}`
      if args && TreeSitter.node_type(args) == "template_string" && (method = effect_verb(function, ctx))
        return [Route.new(method, template_path(args, ctx), TreeSitter.call_name_row(function) + 1)]
      end

      # A plain endpoint has no builder links to compose. In a generated
      # group every `.add` contains one, so avoid allocating a link table
      # and resolving the namespace identifier again for every endpoint.
      if method = effect_verb(node, ctx)
        path = second_arg(node).try { |arg| string_value(arg, ctx) }
        return path ? [Route.new(method, path, TreeSitter.call_name_row(node) + 1)] : [] of Route
      end

      links = chain_links(node, ctx)
      return descend(node) { |child| effect_routes(child, ctx) } if links.empty?

      # Innermost link first, iteratively: a generated chain thousands of
      # links long must not recurse once per link.
      routes = receiver(links.last[1]).try { |head| effect_operand(head, ctx) } || [] of Route
      links.reverse_each do |property, call|
        # Group links such as `.add` cannot be endpoint verbs. Their
        # receivers include the preceding chain, so skip that inspection.
        if EFFECT_VERBS.has_key?(property) && (method = effect_verb(call, ctx))
          path = second_arg(call).try { |arg| string_value(arg, ctx) }
          routes << Route.new(method, path, TreeSitter.call_name_row(call) + 1) if path
          next
        end

        added = [] of Route
        each_arg(call) { |arg| added.concat(property == "add" ? effect_operand(arg, ctx) : effect_routes(arg, ctx)) }
        if property == "prefix" && (prefix = first_arg(call).try { |arg| string_value(arg, ctx) })
          routes.each { |route| route.path = URLPath.join(prefix, route.path) }
        elsif (type = EFFECT_FIELDS[property]?) && (schema = first_arg(call))
          routes.each { |route| effect_fields(route, type, schema, ctx) }
        end
        routes.concat(added)
      end
      routes
    end

    # A group named elsewhere in the file: `.add(UsersGroup)`, `AdminGroup.prefix("/admin")`.
    private def effect_operand(node : LibTreeSitter::TSNode, ctx : Context) : Array(Route)
      return effect_routes(node, ctx) unless TreeSitter.node_type(node) == "identifier"
      ctx.resolve(text(node, ctx)) { |decl| effect_routes(decl, ctx) }
    end

    private def effect_fields(route : Route, type : String, schema : LibTreeSitter::TSNode, ctx : Context)
      # Effect sends a GET/HEAD payload as URL search params.
      type = QUERY_METHODS.includes?(route.method) ? "query" : "json" if type == "payload"
      route.add_fields(schema_fields(schema, ctx), type)
    end

    private def effect_verb(call : LibTreeSitter::TSNode, ctx : Context) : String?
      return unless property = call_property(call, ctx)
      object = receiver(call)
      # Type first: every link of a long chain has the whole chain before
      # it as its receiver, and copying that text per link went quadratic.
      return unless object && TreeSitter.node_type(object) == "identifier" && text(object, ctx) == "HttpApiEndpoint"
      EFFECT_VERBS[property]?
    end

    # `/users/${idParam}` with `idParam = HttpApiSchema.param("id", ...)`
    # becomes `/users/:id`.
    private def template_path(template : LibTreeSitter::TSNode, ctx : Context) : String
      String.build do |io|
        TreeSitter.each_named_child(template) do |part|
          if TreeSitter.node_type(part) == "template_substitution"
            name = text(part, ctx)[2..-2].strip
            param = ctx.decls[name]?.try { |decl| call_property(decl, ctx) == "param" ? first_arg(decl) : nil }
            io << ':' << (param.try { |p| string_value(p, ctx) } || name)
          else
            io << text(part, ctx)
          end
        end
      end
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
        first_arg(value).try { |arg| fields.concat(schema_fields(arg, ctx)) }
      end
      fields.uniq
    end

    # --- shared ------------------------------------------------------------

    # Parses `source` and hands each top-level declaration to `collect`.
    # A declaration another router resolved is dropped from the result, so
    # it is reported once, under the outer router's prefix.
    private def extract(source : String, path : String, &collect : LibTreeSitter::TSNode, Context -> Array(Route)) : Array(Route)
      result = [] of Route
      return result if source.empty?

      TreeSitter.parse_js_family(source, path) do |root|
        ctx = Context.new(source)
        roots = [] of Tuple(String?, LibTreeSitter::TSNode)
        each_top_level(root, ctx) do |name, node|
          ctx.decls[name] = node if name
          roots << {name, node}
        end
        # Outer routers are usually declared after the parts they compose,
        # so walking last-to-first lets a sub-router consumed by a later
        # root be skipped instead of walked again; output keeps source order.
        per_root = roots.reverse.map do |name, node|
          {name, name && ctx.used.includes?(name) ? [] of Route : collect.call(node, ctx)}
        end
        per_root.reverse_each do |name, routes|
          result.concat(routes) unless name && ctx.used.includes?(name)
        end
      end
      result
    end

    private def each_top_level(root : LibTreeSitter::TSNode, ctx : Context, &)
      TreeSitter.each_named_child(root) do |stmt|
        if TreeSitter.node_type(stmt) == "export_statement"
          stmt = TreeSitter.field(stmt, "declaration") || TreeSitter.field(stmt, "value") || stmt
        end
        case TreeSitter.node_type(stmt)
        when "lexical_declaration", "variable_declaration"
          TreeSitter.each_named_child(stmt) do |declarator|
            name = TreeSitter.field(declarator, "name")
            value = TreeSitter.field(declarator, "value")
            next unless name && value
            if TreeSitter.node_type(name) == "identifier" && ctx.source.byte_slice(LibTreeSitter.ts_node_start_byte(stmt).to_i, 5) == "const"
              ctx.constants << text(name, ctx)
            end
            yield (TreeSitter.node_type(name) == "identifier" ? text(name, ctx) : nil), TreeSitter.unwrap_expression(value)
          end
        when "class_declaration", "abstract_class_declaration"
          yield TreeSitter.field(stmt, "name").try { |n| text(n, ctx) }, stmt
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
      node = TreeSitter.unwrap_expression(node)
      if depth > 32
        ctx.schema_cutoffs += 1
        return [] of String
      end
      unless TreeSitter.node_type(node).in?("identifier", "shorthand_property_identifier")
        return read_schema_fields(node, ctx, depth).uniq
      end

      # Cache shared declarations, not every inline schema and reference.
      # Copies keep a caller's merge/pick from changing another route.
      decl = ctx.decls[text(node, ctx)]? || return [] of String
      if cached = ctx.schema_cache[decl.id]?
        return cached.dup
      end
      unless ctx.active_schemas.add?(decl.id)
        ctx.schema_cutoffs += 1
        return [] of String
      end
      cutoffs = ctx.schema_cutoffs

      begin
        fields = schema_fields(decl, ctx, depth + 1)
        # A result truncated by depth or a cycle is context-dependent.
        ctx.schema_cache[decl.id] = fields.dup if cutoffs == ctx.schema_cutoffs
        fields
      ensure
        ctx.active_schemas.delete(decl.id)
      end
    end

    private def read_schema_fields(node : LibTreeSitter::TSNode, ctx : Context, depth : Int32) : Array(String)
      fields = [] of String
      case TreeSitter.node_type(node)
      when "object"
        each_pair(node, ctx) { |key| fields << key }
      when "class_declaration", "abstract_class_declaration"
        heritage = nil
        TreeSitter.each_named_child(node) { |child| heritage = child if TreeSitter.node_type(child) == "class_heritage" }
        # TypeScript wraps the superclass in `extends_clause` (beside any
        # `implements_clause`); JavaScript puts it directly under the heritage.
        heritage.try { |h| TreeSitter.first_named_child(h) }
          .try { |expr| TreeSitter.node_type(expr) == "extends_clause" ? TreeSitter.field(expr, "value") : expr }
          .try { |expr| fields = schema_fields(expr, ctx, depth + 1) }
      when "call_expression"
        property = call_property(node, ctx)
        arg = first_arg(node)
        function = TreeSitter.field(node, "function")
        if property && SCHEMA_OBJECT_CALLS.includes?(property)
          fields = schema_fields(arg, ctx, depth + 1) if arg
        elsif function && (curried = call_property(function, ctx)) && SCHEMA_CLASS_CALLS.includes?(curried)
          fields = schema_fields(arg, ctx, depth + 1) if arg
        elsif property.in?("union", "discriminatedUnion")
          alternatives = property == "discriminatedUnion" ? second_arg(node) : arg
          if alternatives && TreeSitter.node_type(alternatives) == "array"
            TreeSitter.each_named_arg(alternatives) { |item| fields.concat(schema_fields(item, ctx, depth + 1)) }
          end
        elsif property.in?("intersection", "Union")
          each_arg(node) { |item| fields.concat(schema_fields(item, ctx, depth + 1)) }
        elsif property
          fields = receiver(node).try { |object| schema_fields(object, ctx, depth + 1) } || fields
          if arg && SCHEMA_MERGE_CALLS.includes?(property)
            fields.concat(schema_fields(arg, ctx, depth + 1))
          elsif arg && property.in?("omit", "pick") && (mask = object_node(arg, ctx))
            selected = {} of String => Bool
            each_pair(mask, ctx) { |key, value| selected[key] = TreeSitter.node_type(value) == "true" }
            fields = property == "omit" ? fields.reject { |key| selected[key]? == true } : fields.select { |key| selected[key]? == true }
          end
        end
      end
      fields
    end

    # Resolve only bounded same-file object aliases. Dynamic values stay
    # unresolved rather than becoming synthetic route or schema keys.
    private def object_node(node : LibTreeSitter::TSNode, ctx : Context, depth : Int32 = 0, consume : Bool = false) : LibTreeSitter::TSNode?
      return if depth > 16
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
      return if depth > 16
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

    private def read_pairs(obj : LibTreeSitter::TSNode, ctx : Context, depth : Int32, &block : String, LibTreeSitter::TSNode ->)
      TreeSitter.each_named_child(obj) do |pair|
        case TreeSitter.node_type(pair)
        when "pair"
          key = TreeSitter.field(pair, "key")
          value = TreeSitter.field(pair, "value")
          next unless key && value
          name = case TreeSitter.node_type(key)
                 when "computed_property_name"
                   TreeSitter.first_named_arg(key).try { |expr| string_value(expr, ctx) }
                 when "string" then string_value(key, ctx)
                 else               text(key, ctx)
                 end
          yield name, TreeSitter.unwrap_expression(value) if name
        when "shorthand_property_identifier"
          yield text(pair, ctx), pair
        when "spread_element"
          if (expr = TreeSitter.first_named_arg(pair)) && (spread = object_node(expr, ctx))
            each_pair(spread, ctx, depth + 1, &block)
          end
        end
      end
    end

    private def object_key?(obj : LibTreeSitter::TSNode, key : String, ctx : Context) : Bool
      found = false
      each_pair(obj, ctx) { |name| found = true if name == key }
      found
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
      return if depth > 16
      type = TreeSitter.node_type(node)
      case type
      when "parenthesized_expression", "as_expression", "satisfies_expression", "non_null_expression", "type_assertion"
        node = TreeSitter.unwrap_expression(node)
        type = TreeSitter.node_type(node)
      end
      case type
      when "string"
        raw = text(node, ctx)
        raw.size >= 2 ? TreeSitter.unescape(raw[1..-2]) : nil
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
      return unless TreeSitter.node_type(node) == "call_expression"
      function = TreeSitter.field(node, "function")
      return unless function && TreeSitter.node_type(function) == "member_expression"
      TreeSitter.field(function, "property").try { |p| text(p, ctx) }
    end

    # `a.b(...)` → `a`.
    private def receiver(call : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      TreeSitter.field(call, "function").try { |function| TreeSitter.field(function, "object") }.try { |object| TreeSitter.unwrap_expression(object) }
    end

    private def first_arg(call : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      TreeSitter.field(call, "arguments").try { |args| nth_arg(args, 0) }
    end

    private def second_arg(call : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      TreeSitter.field(call, "arguments").try { |args| nth_arg(args, 1) }
    end

    private def nth_arg(args : LibTreeSitter::TSNode, n : Int32) : LibTreeSitter::TSNode?
      return unless TreeSitter.node_type(args) == "arguments"
      i = 0
      TreeSitter.each_named_arg(args) do |arg|
        return TreeSitter.unwrap_expression(arg) if i == n
        i += 1
      end
      nil
    end

    private def each_arg(call : LibTreeSitter::TSNode, &)
      args = TreeSitter.field(call, "arguments")
      return unless args && TreeSitter.node_type(args) == "arguments"
      TreeSitter.each_named_arg(args) { |arg| yield TreeSitter.unwrap_expression(arg) }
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
