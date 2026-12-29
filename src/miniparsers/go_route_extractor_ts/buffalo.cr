require "../../utils/ruby_inflector"
require "../../utils/url_path"

module Noir::TreeSitterGoRouteExtractor
  BUFFALO_PACKAGE = "github.com/gobuffalo/buffalo"
  BUFFALO_VERBS   = %w[GET POST PUT PATCH HEAD OPTIONS DELETE]
  record BuffaloRoute, path : String, method : String, line : Int32

  private class BuffaloResource
    property? new_action = false
    property? edit_action = false
    property? custom_key = false
    property key : String?
  end

  def extract_buffalo_routes(source : String, siblings = [source]) : Array(BuffaloRoute)
    routes = [] of BuffaloRoute
    resources = nil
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
          resources ||= buffalo_resources(siblings) if type
          buffalo_resource(routes, path, type, resources, line)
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

  # A resource file can describe many controllers. Parse each sibling at
  # most once per route file and retain only the optional actions and key.
  private def buffalo_resources(siblings)
    resources = {} of String => BuffaloResource
    siblings.each do |source|
      TreeSitter.parse_go(source) do |root|
        values = nil
        TreeSitter.each_named_child(root) do |node|
          next unless TreeSitter.node_type(node) == "method_declaration"
          name = GoBinding.node_field(node, "name", source)
          next unless name.in?("New", "Edit", "ParamKey")
          receiver = TreeSitter.field(node, "receiver") || next
          type = receiver_type_name(receiver, source) || next
          resource = resources[type] ||= BuffaloResource.new
          case name
          when "New"  then resource.new_action = true
          when "Edit" then resource.edit_action = true
          when "ParamKey"
            values ||= collect_package_string_constants(root, source)
            key = constant_string_return(node, source, values)
            # Multiple build variants may disagree about the parameter.
            resource.key = resource.custom_key? && resource.key != key ? nil : key
            resource.custom_key = true
          end
        end
      end
    end
    resources
  end

  private def buffalo_resource(routes, path, type, resources, line)
    %w[GET POST].each { |verb| routes << BuffaloRoute.new(path, verb, line) }
    return unless type
    resource = resources.try &.[type]?
    routes << BuffaloRoute.new(URLPath.absolute_join(path, "new"), "GET", line) if resource.try(&.new_action?)
    key = if resource && resource.custom_key?
            resource.key || return
          else
            RubyInflector.singularize(type.rchop("Resource").underscore) + "_id"
          end
    member = URLPath.absolute_join(path, "{#{key}}")
    %w[GET PUT DELETE].each { |verb| routes << BuffaloRoute.new(member, verb, line) }
    routes << BuffaloRoute.new(URLPath.absolute_join(member, "edit"), "GET", line) if resource.try(&.edit_action?)
  end
end
