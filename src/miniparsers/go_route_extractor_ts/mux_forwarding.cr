module Noir::TreeSitterGoRouteExtractor
  private record MuxRouteHelper, prefixes : Array(String)

  private def mux_args(list)
    args = [] of LibTreeSitter::TSNode
    Noir::TreeSitter.each_named_arg(list) { |arg| args << arg }
    args
  end

  # Meshery registers the same handler under a canonical and a legacy path.
  # Follow a local closure forwarding to a same-file mux helper, or a direct
  # call to that helper. The URI and HTTP methods come from each invocation.
  private def mux_route_helpers(root, source) : Hash(String, MuxRouteHelper)
    helpers = {} of String => MuxRouteHelper
    return helpers unless source.includes?("...") && source.includes?("Methods")
    imports = Noir::GoCalleeExtractor.extract_import_aliases(root, source)
    return helpers unless imports["mux"]?.in?("github.com/gorilla/mux", "github.com/minio/mux") && imports["http"]? == "net/http"

    Noir::TreeSitter.each_named_child(root) do |decl|
      next unless Noir::TreeSitter.node_type(decl) == "function_declaration"
      name = Noir::GoBinding.node_field(decl, "name", source)
      params = mux_helper_params(decl, source, router: true) || next
      statements = mux_helper_statements(decl) || next
      prefixes = mux_args(statements).map { |stmt| mux_helper_prefix(stmt, params, source) }
      next if prefixes.empty? || prefixes.any?(Nil)
      helpers[name] = MuxRouteHelper.new(prefixes.compact)
    end
    helpers
  end

  private def mux_helper_params(fn, source, *, router : Bool) : Array(String)?
    return if Noir::TreeSitter.field(fn, "result")
    param_list = Noir::TreeSitter.field(fn, "parameters") || return
    params = mux_args(param_list)
    return unless params.size == (router ? 4 : 3)
    names = params.map { |arg| Noir::GoBinding.node_field(arg, "name", source) }
    return if names.any?(&.empty?)
    if router
      return unless Noir::GoBinding.node_field(params.shift, "type", source) == "*mux.Router"
    end
    path, handler, methods = params
    return unless Noir::GoBinding.node_field(path, "type", source) == "string"
    return unless Noir::GoBinding.node_field(handler, "type", source) == "http.Handler"
    return unless Noir::TreeSitter.node_type(methods) == "variadic_parameter_declaration" &&
                  Noir::GoBinding.node_field(methods, "type", source) == "string"
    names
  end

  private def mux_helper_statements(fn) : LibTreeSitter::TSNode?
    block = Noir::TreeSitter.field(fn, "body") || return
    list = Noir::TreeSitter.first_named_arg(block) || return
    Noir::TreeSitter.node_type(list) == "statement_list" ? list : block
  end

  private def mux_helper_prefix(statement, names, source) : String?
    return unless Noir::TreeSitter.node_type(statement) == "expression_statement"
    call = Noir::TreeSitter.first_named_arg(statement) || return
    call_fn = Noir::TreeSitter.field(call, "function") || return
    return unless Noir::GoBinding.node_field(call_fn, "field", source) == "Methods"
    args = Noir::TreeSitter.field(call, "arguments") || return
    return unless Noir::TreeSitter.named_arg_count(args) == 1 &&
                  mux_forwards_variadic?(Noir::TreeSitter.first_named_arg(args), names[3], source)
    registration = Noir::TreeSitter.field(call_fn, "operand") || return
    fn = Noir::TreeSitter.field(registration, "function") || return
    return unless Noir::GoBinding.node_field(fn, "field", source) == "Handle" &&
                  Noir::GoBinding.node_field(fn, "operand", source) == names[0]
    args = Noir::TreeSitter.field(registration, "arguments") || return
    items = mux_args(args)
    return unless items.size == 2 && Noir::TreeSitter.node_text(items[1], source) == names[2]
    expr = items[0]
    return "" if Noir::TreeSitter.node_text(expr, source) == names[1]
    return unless Noir::TreeSitter.node_type(expr) == "binary_expression" &&
                  Noir::GoBinding.node_field(expr, "operator", source) == "+" &&
                  Noir::GoBinding.node_field(expr, "right", source) == names[1]
    left = Noir::TreeSitter.field(expr, "left") || return
    if Noir::TreeSitter.node_type(left).in?("interpreted_string_literal", "raw_string_literal")
      decode_string_literal(left, source)
    end
  end

  private def collect_mux_closure(node, source, names) : Nil
    return unless Noir::TreeSitter.node_type(node).in?("short_var_declaration", "assignment_statement")
    left = Noir::TreeSitter.field(node, "left") || return
    right = Noir::TreeSitter.field(node, "right") || return
    name = Noir::TreeSitter.first_named_arg(left) || return
    value = Noir::TreeSitter.first_named_arg(right) || return
    if Noir::TreeSitter.node_type(name) == "identifier" && Noir::TreeSitter.node_type(value) == "func_literal"
      names << Noir::TreeSitter.node_text(name, source)
    end
  end

  private def mux_forwarded_routes(call, source, groups, string_values, helpers, closures) : Array(Route)
    empty = [] of Route
    fn = Noir::TreeSitter.field(call, "function") || return empty
    return empty unless Noir::TreeSitter.node_type(fn) == "identifier"
    name = Noir::TreeSitter.node_text(fn, source)
    return empty unless helpers.has_key?(name) || closures.includes?(name)
    args = Noir::TreeSitter.field(call, "arguments") || return empty
    items = mux_args(args)
    local = Noir::GoBinding.local(name, call, source)
    if local
      value = local.value || return empty
      return empty unless Noir::TreeSitter.node_type(value) == "func_literal"
      forwarded = mux_local_forwarder(value, source, helpers) || return empty
      helper, router = forwarded
    else
      helper = helpers[name]? || return empty
      receiver = items.shift? || return empty
      router = receiver_key(receiver, source) || return empty
    end
    return empty if items.size < 3
    raw = route_path_text(items[0], source, string_values) || return empty
    handler = Noir::TreeSitter.node_text(items[1], source)
    verbs = items[2..].map { |arg| decode_method_token(arg, source) }
    return empty if verbs.any?(&.empty?)
    line = Noir::TreeSitter.node_start_row(call)
    offset = LibTreeSitter.ts_node_end_byte(call).to_i

    helper.prefixes.flat_map do |prefix|
      literal = prefix + raw
      next empty unless literal.starts_with?('/')
      path = group_join(groups[router]? || "", literal)
      verbs.uniq.map do |verb|
        Route.new(router, verb, path, literal, handler, line, offset: offset,
          prefix_unresolved: unread_base?(items[0], source, string_values))
      end
    end
  end

  private def mux_local_forwarder(fn, source, helpers)
    params = mux_helper_params(fn, source, router: false) || return
    statements = mux_helper_statements(fn) || return
    return unless Noir::TreeSitter.named_arg_count(statements) == 1
    stmt = Noir::TreeSitter.first_named_arg(statements) || return
    return unless Noir::TreeSitter.node_type(stmt) == "expression_statement"
    call = Noir::TreeSitter.first_named_arg(stmt) || return
    name = Noir::GoBinding.node_field(call, "function", source)
    helper = helpers[name]? || return
    return if Noir::GoBinding.local(name, call, source)
    args = Noir::TreeSitter.field(call, "arguments") || return
    items = mux_args(args)
    return unless items.size == 4 && Noir::TreeSitter.node_text(items[1], source) == params[0] &&
                  Noir::TreeSitter.node_text(items[2], source) == params[1] &&
                  mux_forwards_variadic?(items[3], params[2], source)
    router = receiver_key(items[0], source) || return
    {helper, router}
  end

  private def mux_forwards_variadic?(arg, name, source) : Bool
    return false unless arg && Noir::TreeSitter.node_type(arg) == "variadic_argument"
    Noir::TreeSitter.first_named_arg(arg).try { |operand| Noir::TreeSitter.node_text(operand, source) } == name
  end
end
