require "../../utils/ruby_inflector"
require "../../utils/url_path"

module Noir::TreeSitterGoRouteExtractor
  BUFFALO_PACKAGE = "github.com/gobuffalo/buffalo"
  BUFFALO_VERBS   = %w[GET POST PUT PATCH HEAD OPTIONS DELETE]
  record BuffaloRoute, path : String, method : String, line : Int32

  def extract_buffalo_routes(source : String, siblings = [source]) : Array(BuffaloRoute)
    routes = [] of BuffaloRoute
    TreeSitter.parse_go(source) do |root|
      aliases = app_import_aliases(root, source, BUFFALO_PACKAGE)
      next if aliases.empty?
      values = collect_string_values(root, source)
      types = collect_controller_var_types(root, source)
      TreeSitter.walk(root) do |call|
        next unless TreeSitter.node_type(call) == "call_expression"
        fn = TreeSitter.field(call, "function") || next
        method = GoBinding.node_field(fn, "field", source)
        next unless BUFFALO_VERBS.includes?(method) || method.in?("ANY", "Resource", "Redirect")
        receiver = TreeSitter.field(fn, "operand") || next
        prefix = buffalo_prefix(receiver, source, aliases, values) || next
        args = TreeSitter.field(call, "arguments") || next
        items = [] of LibTreeSitter::TSNode
        TreeSitter.each_named_arg(args) { |arg| items << arg }
        next if items.size < 2
        raw = string_expr_text(items[method == "Redirect" ? 1 : 0], source, values) || next
        path = URLPath.absolute_join(prefix, raw)
        line = TreeSitter.node_start_row(call) + 1
        case method
        when "ANY"
          BUFFALO_VERBS.each { |verb| routes << BuffaloRoute.new(path, verb, line) }
        when "Resource"
          type = controller_type_name(items[1], source, types)
          buffalo_resource(routes, path, type, siblings, line)
        else
          routes << BuffaloRoute.new(path, method == "Redirect" ? "GET" : method, line)
        end
      end
    end
    routes
  end

  # Follow the receiver to its actual binding. A different client's GET
  # in the same file or an unknown group prefix must not become a route.
  private def buffalo_prefix(node, source, aliases, values, depth = 0) : String?
    return if depth > 24
    case TreeSitter.node_type(node)
    when "identifier"
      local = GoBinding.local(TreeSitter.node_text(node, source), node, source) || return
      if value = local.value
        return buffalo_prefix(value, source, aliases, values, depth + 1)
      end
      "" if aliases.any? { |name| local.type == "*#{name}.App" }
    when "call_expression"
      fn = TreeSitter.field(node, "function") || return
      receiver = TreeSitter.field(fn, "operand") || return
      case GoBinding.node_field(fn, "field", source)
      when "New"
        name = TreeSitter.node_text(receiver, source)
        "" if aliases.includes?(name) && !GoBinding.local(name, receiver, source)
      when "Group", "Resource"
        prefix = buffalo_prefix(receiver, source, aliases, values, depth + 1) || return
        args = TreeSitter.field(node, "arguments") || return
        arg = TreeSitter.first_named_arg(args) || return
        group = string_expr_text(arg, source, values) || return
        URLPath.absolute_join(prefix, group)
      end
    end
  end

  private def buffalo_resource(routes, path, type, siblings, line)
    %w[GET POST].each { |verb| routes << BuffaloRoute.new(path, verb, line) }
    return unless type
    methods = Set(String).new
    key = nil
    siblings.each do |source|
      next unless source.includes?(type)
      TreeSitter.parse_go(source) do |root|
        TreeSitter.walk(root) do |node|
          next unless TreeSitter.node_type(node) == "method_declaration"
          receiver = TreeSitter.field(node, "receiver") || next
          next unless receiver_type_name(receiver, source) == type
          methods << GoBinding.node_field(node, "name", source)
        end
      end
      key ||= extract_string_method_constant(source, type, "ParamKey")
    end
    routes << BuffaloRoute.new(URLPath.absolute_join(path, "new"), "GET", line) if methods.includes?("New")
    return if methods.includes?("ParamKey") && !key
    key ||= RubyInflector.singularize(type.rchop("Resource").underscore) + "_id"
    member = URLPath.absolute_join(path, "{#{key}}")
    %w[GET PUT DELETE].each { |verb| routes << BuffaloRoute.new(member, verb, line) }
    routes << BuffaloRoute.new(URLPath.absolute_join(member, "edit"), "GET", line) if methods.includes?("Edit")
  end
end
