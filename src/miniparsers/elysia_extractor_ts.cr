require "../utils/url_path"
require "../ext/tree_sitter/tree_sitter"
require "../models/endpoint"
require "./js_callee_extractor"
require "./js_handler_request_fields"

module Noir
  # Tree-sitter-backed Elysia extractor.
  #
  # Elysia uses a chained-method DSL similar to Hono / Itty:
  #
  # ```
  # const app = new Elysia()
  #     .get('/users', () => ...)
  #     .post('/users', ({ body }) => body)
  #     .get('/users/:id', ({ params }) => params.id)
  #     .group('/api/v1', (app) =>
  #         app
  #             .get('/health', () => 'ok')
  #             .post('/submit', ({ body }) => body)
  #     )
  #     .listen(3000)
  # ```
  #
  # Recognised:
  #
  #   * Verb methods on any chain receiver: `.get` `.post` `.put`
  #     `.delete` `.patch` `.head` `.options` `.all` (the wildcard
  #     verb fans out to GET/POST/PUT/DELETE/PATCH).
  #   * `.group(prefix, fn)` — `fn`'s body is walked with the
  #     prefix joined onto the surrounding scope.
  #   * `.guard(opts, fn)` and `.use(plugin)` — pass-through
  #     wrappers; descend the inner body without changing prefix.
  #   * Handler-body scanning for `query.X`, `headers.X`,
  #     `cookie.X`, and bare `body` access. `params.X` is
  #     intentionally skipped — the URL placeholder already gives
  #     the path Param via the optimizer. Only the handler context
  #     and bindings derived from it contribute request fields.
  #
  # Out of scope for this first cut:
  #
  #   * `.use(somePlugin)` doesn't follow into the plugin file —
  #     plugin-defined routes need cross-file resolution.
  #   * Typed schema (`{ body: t.Object({...}) }`) constraint
  #     synthesis. The `body` Param is emitted but its `value`
  #     stays empty (the schema is a typebox literal).
  #   * `.derive` / `.state` / `.decorate` are pass-through
  #     wrappers conceptually but none of them register routes —
  #     skipping them also skips any inner verb calls. Real-world
  #     usage rarely puts routes inside these blocks.
  module TreeSitterElysiaExtractor
    extend self
    include JSTSAstHelpers

    REQUEST_GROUPS = {"query" => :query, "headers" => :header, "cookie" => :cookie, "body" => :body}

    HTTP_VERB_METHODS = {
      "get"     => "GET",
      "post"    => "POST",
      "put"     => "PUT",
      "delete"  => "DELETE",
      "patch"   => "PATCH",
      "head"    => "HEAD",
      "options" => "OPTIONS",
      "trace"   => "TRACE",
      "connect" => "CONNECT",
    }

    ALL_VERBS = ["GET", "POST", "PUT", "DELETE", "PATCH"]

    GROUP_METHODS       = Set{"group"}
    TRANSPARENT_METHODS = Set{"guard", "use"}

    # Route and group paths are written as either a quoted string or a
    # backtick template literal — tree-sitter-javascript emits
    # `template_string` for the latter, and every path gate below accepts
    # both. `decode_string` has always known how to unwrap them; only the
    # call-site gates rejected backticks.

    struct Route
      getter verb : String
      getter path : String
      getter line : Int32
      getter? has_body : Bool
      getter query_params : Array(String)
      getter header_params : Array(String)
      getter cookie_params : Array(String)
      getter callees : Array(JSCalleeExtractor::Entry)

      def initialize(@verb, @path, @line, @has_body,
                     @query_params, @header_params, @cookie_params,
                     @callees = [] of JSCalleeExtractor::Entry)
      end
    end

    def extract_routes(source : String, include_callees : Bool = false, path : String = "") : Array(Route)
      routes = [] of Route
      Noir::TreeSitter.parse_js_family(source, path) do |root|
        walk(root, source, "", routes, 0, include_callees)
      end
      routes
    end

    # ---- traversal --------------------------------------------------

    # `chained` is set while descending a chain's own links, so the chain
    # head's `new Elysia({ prefix })` is read once, at the outermost call.
    private def walk(node : LibTreeSitter::TSNode, source : String, prefix : String, routes : Array(Route), depth : Int32, include_callees : Bool, chained : Bool = false)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH

      if Noir::TreeSitter.node_type(node) == "call_expression"
        method = chain_method_name(node, source)
        if !chained && route_chain_method?(method) && (ctor_prefix = constructor_prefix(node, source))
          prefix = Noir::URLPath.join_trimmed(prefix, ctor_prefix)
        end
        case
        when HTTP_VERB_METHODS.has_key?(method)
          emit_route(node, source, HTTP_VERB_METHODS[method], prefix, routes, include_callees)
          walk_chain_predecessor(node, source, prefix, routes, depth, include_callees)
          return
        when method == "all"
          ALL_VERBS.each { |verb| emit_route(node, source, verb, prefix, routes, include_callees) }
          walk_chain_predecessor(node, source, prefix, routes, depth, include_callees)
          return
        when GROUP_METHODS.includes?(method)
          handle_group(node, source, prefix, routes, depth, include_callees)
          walk_chain_predecessor(node, source, prefix, routes, depth, include_callees)
          return
        when TRANSPARENT_METHODS.includes?(method)
          handle_transparent(node, source, prefix, routes, depth, include_callees)
          walk_chain_predecessor(node, source, prefix, routes, depth, include_callees)
          return
        end
      end

      # An unrecognised link (`.onError(...)`) keeps the chain going through
      # its receiver, so the links below it don't re-apply the head's prefix;
      # its arguments start fresh.
      link = chained && {"call_expression", "member_expression"}.includes?(Noir::TreeSitter.node_type(node))
      Noir::TreeSitter.each_named_child(node) do |child|
        walk(child, source, prefix, routes, depth + 1, include_callees, chained: link)
        link = false
      end
    end

    # Continue down the chain into the prior link's call_expression
    # — `a.get(...).post(...)` outer has the inner `a.get(...)` as
    # the member_expression's first child.
    private def walk_chain_predecessor(call : LibTreeSitter::TSNode, source : String, prefix : String, routes : Array(Route), depth : Int32, include_callees : Bool)
      callee = Noir::TreeSitter.first_named_child(call)
      return unless callee
      return unless Noir::TreeSitter.node_type(callee) == "member_expression"
      inner = Noir::TreeSitter.first_named_child(callee).try { |n| Noir::TreeSitter.unwrap_expression(n) }
      return unless inner
      walk(inner, source, prefix, routes, depth + 1, include_callees, chained: true) if Noir::TreeSitter.node_type(inner) == "call_expression"
    end

    private def route_chain_method?(method : String) : Bool
      HTTP_VERB_METHODS.has_key?(method) || method == "all" ||
        GROUP_METHODS.includes?(method) || TRANSPARENT_METHODS.includes?(method)
    end

    # The `prefix` option of the `new Elysia({ prefix: '/v1' })` a chain
    # starts from. Iterative, and run once per chain, so long chains stay
    # linear.
    private def constructor_prefix(call : LibTreeSitter::TSNode, source : String) : String?
      node = call
      while Noir::TreeSitter.node_type(node) == "call_expression"
        callee = Noir::TreeSitter.first_named_child(node)
        return unless callee && Noir::TreeSitter.node_type(callee) == "member_expression"
        node = Noir::TreeSitter.first_named_child(callee).try { |n| Noir::TreeSitter.unwrap_expression(n) } || return
      end
      return unless Noir::TreeSitter.node_type(node) == "new_expression"
      ctor = Noir::TreeSitter.field(node, "constructor")
      return unless ctor && Noir::TreeSitter.node_text(ctor, source) == "Elysia"
      options = Noir::TreeSitter.field(node, "arguments").try { |args| Noir::TreeSitter.first_named_arg(args) }.try { |arg| Noir::TreeSitter.unwrap_expression(arg) }
      return unless options && Noir::TreeSitter.node_type(options) == "object"
      Noir::TreeSitter.each_named_child(options) do |pair|
        next unless Noir::TreeSitter.node_type(pair) == "pair"
        key = Noir::TreeSitter.field(pair, "key")
        value = Noir::TreeSitter.field(pair, "value").try { |v| Noir::TreeSitter.unwrap_expression(v) }
        next unless key && value && decode_string(key, source) == "prefix"
        return decode_string(value, source) if {"string", "template_string"}.includes?(Noir::TreeSitter.node_type(value))
      end
      nil
    end

    private def handle_group(call : LibTreeSitter::TSNode, source : String, prefix : String, routes : Array(Route), depth : Int32, include_callees : Bool)
      args = arguments_node(call)
      return unless args

      group_path : String? = nil
      group_body : LibTreeSitter::TSNode? = nil
      Noir::TreeSitter.each_named_arg(args) do |arg|
        arg = Noir::TreeSitter.unwrap_expression(arg)
        case Noir::TreeSitter.node_type(arg)
        when "string", "template_string"
          group_path ||= decode_string(arg, source)
        when "arrow_function"
          group_body ||= arrow_body(arg)
        end
      end
      return unless group_path && group_body

      new_prefix = Noir::URLPath.join_trimmed(prefix, group_path)
      walk(group_body, source, new_prefix, routes, depth + 1, include_callees)
    end

    private def handle_transparent(call : LibTreeSitter::TSNode, source : String, prefix : String, routes : Array(Route), depth : Int32, include_callees : Bool)
      args = arguments_node(call)
      return unless args
      Noir::TreeSitter.each_named_arg(args) do |arg|
        arg = Noir::TreeSitter.unwrap_expression(arg)
        case Noir::TreeSitter.node_type(arg)
        when "arrow_function"
          if body = arrow_body(arg)
            walk(body, source, prefix, routes, depth + 1, include_callees)
          end
        when "call_expression"
          # `.use(new Elysia({ prefix: '/admin' }).get(...))` — an inline
          # plugin instance, whose own chain carries its prefix.
          walk(arg, source, prefix, routes, depth + 1, include_callees)
        end
      end
    end

    private def emit_route(call : LibTreeSitter::TSNode, source : String, verb : String, prefix : String, routes : Array(Route), include_callees : Bool)
      args = arguments_node(call)
      return unless args

      arguments = [] of LibTreeSitter::TSNode
      Noir::TreeSitter.each_named_arg(args) do |arg|
        arguments << Noir::TreeSitter.unwrap_expression(arg)
      end
      path_arg = arguments.first? || return
      return unless {"string", "template_string"}.includes?(Noir::TreeSitter.node_type(path_arg))
      path = decode_string(path_arg, source)
      handler = arguments[1]?
      if handler && !{"arrow_function", "function_expression", "generator_function"}.includes?(Noir::TreeSitter.node_type(handler))
        handler = nil
      end

      full_path = Noir::URLPath.join_trimmed(prefix, path)
      line = Noir::TreeSitter.call_name_row(call)

      fields = JSHandlerRequestFields.new(source, REQUEST_GROUPS, handler)
      callees = [] of JSCalleeExtractor::Entry
      callees = JSCalleeExtractor.callees_for_handler_node(handler, source, "") if handler && include_callees

      routes << Route.new(verb, full_path, line, fields.has_body?,
        fields.query_params, fields.header_params, fields.cookie_params, callees)
    end

    # ---- shape helpers ----------------------------------------------

    # `field("body")`, not "the child after the parameters": TypeScript puts
    # a `return_type` (and `type_parameters`) between the two.
    private def arrow_body(arrow : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      Noir::TreeSitter.field(arrow, "body")
    end
  end
end
