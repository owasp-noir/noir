require "./js_route_imports"
require "./js_serverless_function_extractor"

module Noir::MiddyHttpRouter
  extend self

  alias Node = LibTreeSitter::TSNode
  record Route, path : String, method : String, line : Int32, handler : JSServerlessFunctionExtractor::Handler?

  PACKAGE = "@middy/http-router"

  # Only read tables passed to the imported default factory, whether the
  # argument is an array or the options object with a routes property.
  def extract(source : String, path : String, callees : Bool = false) : Array(Route)
    routes = [] of Route
    return routes unless source.includes?(PACKAGE)
    factories = Set(String).new
    JSRouteImports.each(JSRouteExtractor.strip_js_comments(source)) do |name, package, member|
      factories << name if package == PACKAGE && !member
    end
    return routes if factories.empty?

    visited = Set(UInt32).new
    JSHandlerTable.each_module_call(source, path, callees) do |call, bindings|
      fn = TreeSitter.field(call, "function") || next
      next unless factories.includes?(TreeSitter.node_text(fn, source))
      args = TreeSitter.field(call, "arguments") || next
      arg = TreeSitter.first_named_arg(args) || next
      table = bindings.resolve_value(arg)
      if TreeSitter.node_type(table) == "object"
        entries = properties(table, source, bindings)["routes"]? || next
        table = bindings.resolve_value(entries)
      end
      read_table(table, bindings, source, visited, routes)
    end
    routes
  end

  private def read_table(table : Node, bindings, source : String, visited, routes) : Nil
    return unless TreeSitter.node_type(table) == "array"
    return unless visited.add?(LibTreeSitter.ts_node_start_byte(table))
    TreeSitter.each_named_arg(table) do |element|
      node = bindings.resolve_value(element)
      if TreeSitter.node_type(node) == "spread_element"
        nested = TreeSitter.first_named_arg(node) || next
        read_table(bindings.resolve_value(nested), bindings, source, visited, routes)
        next
      end
      next unless TreeSitter.node_type(node) == "object"
      fields = properties(node, source, bindings)
      method = fields["method"]?.try { |value| bindings.literal(value) } || next
      next unless method == "ANY" || JSHandlerTable::KNOWN_METHODS.includes?(method)
      path = fields["path"]?.try { |value| bindings.literal(value) } || next
      next unless path.starts_with?('/')
      handler = fields["handler"]? || next
      line = TreeSitter.node_start_row(node) + 1
      fn = bindings.handler(handler, line)
      resolved = fn.try { |value| JSServerlessFunctionExtractor.handler("handler", value, line) }
      routes << Route.new(path == "/" ? path : path.rchop('/'), method, line, resolved)
    end
  end

  private def properties(object : Node, source : String, bindings) : Hash(String, Node)
    fields = {} of String => Node
    TreeSitter.each_named_arg(object) do |member|
      case TreeSitter.node_type(member)
      when "shorthand_property_identifier"
        fields[TreeSitter.node_text(member, source)] = member
      when "pair", "method_definition"
        key = TreeSitter.field(member, "key") || TreeSitter.field(member, "name") || next
        if TreeSitter.node_type(key) == "computed_property_name"
          name = TreeSitter.first_named_arg(key).try { |expr| bindings.literal(expr) }
          unless name
            fields.clear
            next
          end
        else
          name = TreeSitter.node_text(key, source).strip('"').strip('\'')
        end
        fields[name] = TreeSitter.field(member, "value") || member
      when "spread_element"
        # Unknown properties can override anything written before them.
        fields.clear
      end
    end
    fields
  end
end
