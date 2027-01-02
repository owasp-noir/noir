require "../ext/tree_sitter/tree_sitter"
require "../models/endpoint"
require "./js_callee_extractor"
require "./js_handler_request_fields"
require "./hapi_route_loops"

module Noir
  # Tree-sitter-backed Hapi extractor.
  #
  # Hapi routes are object-literal configs passed to
  # `server.route({...})` (or an array of them):
  #
  # ```
  # server.route({
  #     method: 'GET',
  #     path: '/users/{id}',
  #     handler: (request, h) => { ... }
  # });
  #
  # server.route([
  #     { method: 'POST', path: '/users', handler: ... },
  #     { method: ['PUT', 'PATCH'], path: '/users/{id}', handler: ... },
  # ]);
  # ```
  #
  # Recognised:
  #
  #   * Single object or array-of-objects route config.
  #   * `method:` as a string, an array of strings, or `'*'`
  #     (any-method — fans out to GET/POST/PUT/DELETE/PATCH).
  #   * `path:` as a string literal.
  #   * `handler:` arrow function — body scanned for
  #     `request.query.X`, `request.headers['x']` /
  #     `request.headers.x`, `request.payload`, `request.state.X`.
  #
  # Out of scope for this first cut:
  #
  #   * `options.validate` constraint synthesis (Joi schemas).
  #   * Pre-handler chains (`pre: [...]`).
  #   * `server.route` registered through plugins / wildcards in the
  #     receiver (`api.route`, etc.) — receiver name is ignored, so
  #     only the `.route(...)` shape matters.
  module TreeSitterHapiExtractor
    extend self
    include JSTSAstHelpers

    REQUEST_GROUPS = {"query" => :query, "headers" => :header, "state" => :cookie, "payload" => :body}

    ANY_METHOD_VERBS = ["GET", "POST", "PUT", "DELETE", "PATCH"]

    HTTP_VERBS = Set{
      "GET", "POST", "PUT", "DELETE", "PATCH",
      "HEAD", "OPTIONS",
    }

    # `path:` is written as either a quoted string or a backtick template
    # literal — tree-sitter-javascript emits `template_string` for the
    # latter. `decode_string` has always known how to unwrap both; the
    # gate below rejecting backticks dropped the whole route object.
    STRING_LITERAL_TYPES = Set{"string", "template_string"}

    LOOP_RE = /\.\s*forEach\s*\(|\bfor\s*\(/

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

    # `module_exports`: the module's exported value is a route config too
    # (`module.exports = {...}`, `= [...]`, `= Helpers.withDefaults({...})`,
    # `export default {...}`), as in a haute-couture `routes/` module, which
    # haute-couture hands to `server.route()` itself.
    #
    # `references`: names handed to `server.route(name)` (or spread into its
    # array) that no declaration in this file binds, for the caller to
    # resolve through the file's imports and `extract_exported_routes`.
    def extract_routes(source : String, include_callees : Bool = false, module_exports : Bool = false, path : String = "", references : Array(String)? = nil) : Array(Route)
      routes = [] of Route
      Noir::TreeSitter.parse_js_family(source, path) do |root|
        decls = config_declarations(root, source)
        loops = HapiRouteLoops.new(root, source) if source.matches?(LOOP_RE)
        walk(root, source, routes, 0, include_callees, module_exports, decls, references, loops)
      end
      routes
    end

    # The route config a module exports as `name` (`exports.name = [...]`,
    # `export const name`, `module.exports = { name }`), or its default
    # export when `name` is nil; another file passes it to `server.route()`.
    def extract_exported_routes(source : String, name : String?, include_callees : Bool = false, path : String = "") : Array(Route)
      routes = [] of Route
      Noir::TreeSitter.parse_js_family(source, path) do |root|
        decls = config_declarations(root, source)
        value = nil.as(LibTreeSitter::TSNode?)
        Noir::TreeSitter.each_named_child(root) do |stmt|
          stmt = Noir::TreeSitter.first_named_child(stmt) || next if Noir::TreeSitter.node_type(stmt) == "expression_statement"
          found = name ? named_export_value(stmt, source, name, decls) : exported_value(stmt, source)
          value = found if found
        end
        value.try { |v| emit_exported(v, source, routes, include_callees, decls, nil) }
      end
      routes
    end

    # Top-level and function-local `NAME = {...}` / `NAME = [...]` bindings,
    # first declaration wins.
    private def config_declarations(root : LibTreeSitter::TSNode, source : String) : Hash(String, LibTreeSitter::TSNode)
      decls = Hash(String, LibTreeSitter::TSNode).new
      Noir::TreeSitter.walk(root) do |node|
        next unless Noir::TreeSitter.node_type(node) == "variable_declarator"
        name = Noir::TreeSitter.field(node, "name") || next
        value = Noir::TreeSitter.field(node, "value") || next
        next unless Noir::TreeSitter.node_type(name) == "identifier"
        value = Noir::TreeSitter.unwrap_expression(value)
        next unless {"object", "array"}.includes?(Noir::TreeSitter.node_type(value))
        decls[Noir::TreeSitter.node_text(name, source)] ||= value
      end
      decls
    end

    private def named_export_value(stmt : LibTreeSitter::TSNode, source : String, name : String, decls : Hash(String, LibTreeSitter::TSNode)) : LibTreeSitter::TSNode?
      case Noir::TreeSitter.node_type(stmt)
      when "assignment_expression"
        left = Noir::TreeSitter.field(stmt, "left") || return
        right = Noir::TreeSitter.field(stmt, "right") || return
        left_text = Noir::TreeSitter.node_text(left, source)
        return right if left_text == "exports.#{name}" || left_text == "module.exports.#{name}"
        return unless left_text == "module.exports"
        right = Noir::TreeSitter.unwrap_expression(right)
        return unless Noir::TreeSitter.node_type(right) == "object"
        Noir::TreeSitter.each_named_child(right) do |entry|
          case Noir::TreeSitter.node_type(entry)
          when "shorthand_property_identifier"
            return decls[name]? if Noir::TreeSitter.node_text(entry, source) == name
          when "pair"
            key, value = pair_key_value(entry, source)
            return value if key == name
          end
        end
      when "export_statement"
        decl = Noir::TreeSitter.field(stmt, "declaration") || return
        Noir::TreeSitter.each_named_child(decl) do |declarator|
          next unless Noir::TreeSitter.node_type(declarator) == "variable_declarator"
          next unless Noir::TreeSitter.field(declarator, "name").try { |n| Noir::TreeSitter.node_text(n, source) } == name
          return Noir::TreeSitter.field(declarator, "value")
        end
      end
      nil
    end

    # ---- traversal --------------------------------------------------

    private def walk(node : LibTreeSitter::TSNode, source : String, routes : Array(Route), depth : Int32, include_callees : Bool, module_exports : Bool, decls : Hash(String, LibTreeSitter::TSNode), refs : Array(String)?, loops : HapiRouteLoops? = nil)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH

      if Noir::TreeSitter.node_type(node) == "call_expression" && route_call?(node, source)
        emit_routes(node, source, routes, include_callees, decls, refs) unless loops && emit_rows(node, source, routes, include_callees, loops, decls, refs)
        return
      end
      # No early return: a plugin exported from `routes/` still registers
      # its own `server.route(...)` calls below.
      if module_exports && (exported = exported_value(node, source))
        emit_exported(exported, source, routes, include_callees, decls, refs)
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        walk(child, source, routes, depth + 1, include_callees, module_exports, decls, refs, loops)
      end
    end

    private def emit_exported(value : LibTreeSitter::TSNode, source : String, routes : Array(Route), include_callees : Bool, decls : Hash(String, LibTreeSitter::TSNode), refs : Array(String)?)
      if Noir::TreeSitter.node_type(value) == "call_expression"
        emit_routes(value, source, routes, include_callees, decls, refs)
      else
        emit_config(value, source, routes, include_callees, decls, refs)
      end
    end

    private def exported_value(node : LibTreeSitter::TSNode, source : String) : LibTreeSitter::TSNode?
      case Noir::TreeSitter.node_type(node)
      when "assignment_expression"
        left = Noir::TreeSitter.first_named_child(node) || return
        return unless Noir::TreeSitter.node_text(left, source) == "module.exports"
      when "export_statement"
        return unless Noir::TreeSitter.node_text(node, source).starts_with?("export default")
      else
        return
      end
      value = nil.as(LibTreeSitter::TSNode?)
      Noir::TreeSitter.each_named_child(node) { |child| value = child }
      value.try { |v| Noir::TreeSitter.unwrap_expression(v) }
    end

    private def route_call?(call : LibTreeSitter::TSNode, source : String) : Bool
      callee = Noir::TreeSitter.first_named_child(call)
      return false unless callee
      return false unless Noir::TreeSitter.node_type(callee) == "member_expression"

      Noir::TreeSitter.each_named_child(callee) do |child|
        if Noir::TreeSitter.node_type(child) == "property_identifier"
          return Noir::TreeSitter.node_text(child, source) == "route"
        end
      end
      false
    end

    private def emit_routes(call : LibTreeSitter::TSNode, source : String, routes : Array(Route), include_callees : Bool, decls : Hash(String, LibTreeSitter::TSNode), refs : Array(String)?)
      args = arguments_node(call)
      return unless args

      Noir::TreeSitter.each_named_child(args) do |arg|
        emit_config(arg, source, routes, include_callees, decls, refs)
      end
    end

    # A call in a loop over a static table, once per row. False, with nothing
    # reported, unless every route of every row is known.
    private def emit_rows(call : LibTreeSitter::TSNode, source : String, routes : Array(Route), include_callees : Bool, loops : HapiRouteLoops,
                          decls : Hash(String, LibTreeSitter::TSNode), refs : Array(String)?) : Bool
      args = arguments_node(call) || return false
      config = Noir::TreeSitter.first_named_arg(args).try { |arg| Noir::TreeSitter.unwrap_expression(arg) } || return false
      rows = loops.rows(call)
      unless rows
        loops.whole_table(call, config).try { |name| refs.try { |r| r << name unless r.includes?(name) } }
        return false
      end
      found = [] of Route
      fixed = [] of LibTreeSitter::TSNode
      rows.each_with_index do |row, i|
        object = loops.value(config, row)
        return false unless object.is_a?(LibTreeSitter::TSNode)
        if Noir::TreeSitter.node_type(object) == "array"
          Noir::TreeSitter.each_named_arg(object) do |item|
            # A name or a spread beside the routes of the row, as without a loop.
            if Noir::TreeSitter.node_type(item).in?("identifier", "spread_element")
              fixed << item if i == 0
            else
              return false unless emit_row(item, source, found, include_callees, loops, row)
            end
          end
        else
          return false unless emit_row(object, source, found, include_callees, loops, row)
        end
      end
      return false if found.empty?
      fixed.each { |item| emit_config(item, source, routes, include_callees, decls, refs) }
      routes.concat(found)
      true
    end

    private def emit_row(obj : LibTreeSitter::TSNode, source : String, routes : Array(Route), include_callees : Bool, loops : HapiRouteLoops, row : HapiRouteLoops::Row) : Bool
      return false unless Noir::TreeSitter.node_type(obj) == "object"
      fields = {} of String => LibTreeSitter::TSNode
      Noir::TreeSitter.each_named_arg(obj) do |member|
        if Noir::TreeSitter.node_type(member) == "spread_element"
          spread = Noir::TreeSitter.first_named_arg(member).try { |inner| loops.value(inner, row) }
          # What is not known may replace the method or the path.
          return false unless spread.is_a?(LibTreeSitter::TSNode)
          fields.merge!(loops.members(spread) || return false)
        else
          key = Noir::TreeSitter.field(member, "key") || Noir::TreeSitter.field(member, "name") || member
          fields[decode_string(key, source)] = Noir::TreeSitter.field(member, "value") || member
        end
      end
      path = fields["path"]?.try { |node| loops.value(node, row) }
      return false unless path.is_a?(String)
      methods = [] of String
      case method = fields["method"]?.try { |node| loops.value(node, row) }
      when String                then add_method(method, methods)
      when LibTreeSitter::TSNode then collect_method_values(method, source, methods)
      end
      return false if methods.empty?
      handler = fields["handler"]? || (fields["options"]? || fields["config"]?).try do |options|
        inner = loops.value(options, row)
        object_handler(inner, source) || shorthand_handler(inner, source) if inner.is_a?(LibTreeSitter::TSNode)
      end
      # A method (`handler(request) {}`) is the node itself.
      if handler && Noir::TreeSitter.node_type(handler) != "method_definition"
        found = loops.value(handler, row)
        handler = found.is_a?(LibTreeSitter::TSNode) ? found : nil
      end
      add_routes(methods, path, obj, handler, source, routes, include_callees)
      true
    end

    private def shorthand_handler(options : LibTreeSitter::TSNode, source : String) : LibTreeSitter::TSNode?
      Noir::TreeSitter.each_named_arg(options) do |member|
        return member if Noir::TreeSitter.node_type(member) == "shorthand_property_identifier" && Noir::TreeSitter.node_text(member, source) == "handler"
      end
      nil
    end

    # One route config object, or an array of them; a name or a spread
    # (`[...userRoutes, ...noteRoutes]`) stands for the config it binds.
    private def emit_config(node : LibTreeSitter::TSNode, source : String, routes : Array(Route), include_callees : Bool, decls : Hash(String, LibTreeSitter::TSNode), refs : Array(String)?, hops : Int32 = 0)
      node = Noir::TreeSitter.unwrap_expression(node)
      case Noir::TreeSitter.node_type(node)
      when "object"
        emit_route_object(node, source, routes, include_callees)
      when "array"
        Noir::TreeSitter.each_named_child(node) do |elem|
          elem = Noir::TreeSitter.unwrap_expression(elem)
          case Noir::TreeSitter.node_type(elem)
          when "object"
            emit_route_object(elem, source, routes, include_callees)
          when "identifier", "spread_element"
            emit_config(elem, source, routes, include_callees, decls, refs, hops)
          end
        end
      when "spread_element"
        Noir::TreeSitter.first_named_arg(node).try { |inner| emit_config(inner, source, routes, include_callees, decls, refs, hops) }
      when "identifier"
        name = Noir::TreeSitter.node_text(node, source)
        if value = decls[name]?
          # A self-referencing spread (`const a = [...a]`) must terminate.
          emit_config(value, source, routes, include_callees, decls, refs, hops + 1) if hops < 4
        else
          refs.try { |r| r << name unless r.includes?(name) }
        end
      end
    end

    private def emit_route_object(obj : LibTreeSitter::TSNode, source : String, routes : Array(Route), include_callees : Bool)
      methods = [] of String
      path : String? = nil
      handler = object_handler(obj, source)

      Noir::TreeSitter.each_named_child(obj) do |pair|
        next unless Noir::TreeSitter.node_type(pair) == "pair"
        key, value = pair_key_value(pair, source)
        next unless value

        case key
        when "method"
          collect_method_values(value, source, methods)
        when "path"
          path = decode_string(value, source) if STRING_LITERAL_TYPES.includes?(Noir::TreeSitter.node_type(value))
        when "options", "config"
          # `options: { auth, handler }`, the shape hapi 17+ documents.
          handler ||= object_handler(value, source) if Noir::TreeSitter.node_type(value) == "object"
        end
      end

      resolved_path = path
      return if resolved_path.nil?
      add_routes(methods, resolved_path, obj, handler, source, routes, include_callees)
    end

    private def add_routes(methods : Array(String), path : String, obj : LibTreeSitter::TSNode, handler : LibTreeSitter::TSNode?, source : String, routes : Array(Route), include_callees : Bool)
      return if methods.empty?
      methods.uniq!
      line = Noir::TreeSitter.node_start_row(obj)

      fields = JSHandlerRequestFields.new(source, REQUEST_GROUPS, handler)
      callees = [] of JSCalleeExtractor::Entry
      callees = JSCalleeExtractor.callees_for_handler_node(handler, source, "") if handler && include_callees

      methods.each do |verb|
        routes << Route.new(verb, path, line, fields.has_body?,
          fields.query_params, fields.header_params, fields.cookie_params, callees)
      end
    end

    private def object_handler(obj : LibTreeSitter::TSNode, source : String) : LibTreeSitter::TSNode?
      handler : LibTreeSitter::TSNode? = nil
      Noir::TreeSitter.each_named_child(obj) do |member|
        case Noir::TreeSitter.node_type(member)
        when "pair"
          key, value = pair_key_value(member, source)
          handler = value if key == "handler" && value
        when "method_definition"
          # Accessors run when the config is read and are not request handlers.
          next if Noir::TreeSitter.node_type(LibTreeSitter.ts_node_child(member, 0)).in?("get", "set")
          name = Noir::TreeSitter.field(member, "name") || next
          handler = member if decode_string(name, source) == "handler"
        end
      end
      handler
    end

    private def pair_key_value(pair : LibTreeSitter::TSNode, source : String) : Tuple(String, LibTreeSitter::TSNode?)
      key = Noir::TreeSitter.field(pair, "key").try { |k| decode_string(k, source) } || ""
      value = Noir::TreeSitter.field(pair, "value").try { |v| Noir::TreeSitter.unwrap_expression(v) }
      {key, value}
    end

    private def add_method(text : String, sink : Array(String))
      text = text.upcase
      if text == "*"
        sink.concat(ANY_METHOD_VERBS)
      elsif HTTP_VERBS.includes?(text)
        sink << text
      end
    end

    private def collect_method_values(value : LibTreeSitter::TSNode, source : String, sink : Array(String))
      case Noir::TreeSitter.node_type(value)
      when "string"
        add_method(decode_string(value, source), sink)
      when "array"
        Noir::TreeSitter.each_named_arg(value) do |elem|
          elem = Noir::TreeSitter.unwrap_expression(elem)
          collect_method_values(elem, source, sink) if Noir::TreeSitter.node_type(elem) == "string"
        end
      end
    end
  end
end
