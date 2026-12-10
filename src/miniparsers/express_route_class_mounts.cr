require "./js_ts_ast_helpers"
require "./js_mount_prefix"

module Noir::ExpressRouteClassMounts
  extend self
  include Noir::JSTSAstHelpers
  alias TS = Noir::TreeSitter
  alias Node = LibTreeSitter::TSNode

  record Parameter, name : String, index : Int32, default : String?
  record Loop, caller : String, offset : Int32, arguments : Array(String), path_members : Array(String),
    classes : Array(String)?, owner : String?, constructor : Bool, parameter : Int32?, bindings : Array(Parameter)
  record Invocation, name : String, constructor : Bool, arguments : Array(String), lists : Hash(Int32, Array(String))
  record RouteClass, name : String, default_export : Bool, default_router : Bool, path : String?,
    sites : Array(Range(Int32, Int32))

  def candidate?(source : String) : Bool
    source.includes?("forEach") && source.includes?("router") && source.includes?("use")
  end

  def loops(source : String, path : String) : Array(Loop)
    result = [] of Loop
    TS.parse_js_family(source, path) do |root|
      TS.walk(root) do |node|
        next unless TS.node_type(node) == "call_expression"
        receiver = member(TS.field(node, "function"), "forEach", source) || next
        callback = TS.field(node, "arguments").try { |args| TS.first_named_arg(args) } || next
        next unless TS.node_type(callback).in?("arrow_function", "function_expression")
        item = parameters(callback, source).first?.try(&.name) || next
        body = TS.field(callback, "body") || next
        classes = route_list(receiver, source)
        owner, constructor, bindings = loop_owner(node, source)
        parameter = bindings.find { |entry| entry.name == identifier(receiver, source) }.try(&.index)
        next unless classes || (owner && parameter)

        TS.walk(body) do |call|
          next unless TS.node_type(call) == "call_expression" && callable_owner(call) == callback
          caller = member(TS.field(call, "function"), "use", source) || next
          caller_name = identifier(caller, source) ||
                        (TS.field(caller, "object").try { |object| TS.node_type(object) } == "this" ? TS.field(caller, "property").try { |property| TS.node_text(property, source) } : nil)
          next unless caller_name
          args = arguments(call)
          target = member(args.last?, "router", source)
          next unless target && identifier(target, source) == item
          path_members = [] of String
          if first = args.first?
            TS.walk(first) do |part|
              if (object = member(part, "path", source)) && identifier(object, source) == item
                path_members << TS.node_text(part, source)
              end
            end
          end
          result << Loop.new(caller_name, LibTreeSitter.ts_node_start_byte(call).to_i,
            args.map { |arg| TS.node_text(arg, source) }, path_members.uniq,
            classes, owner, constructor, parameter, bindings)
        end
      end
    end
    result
  end

  def invocations(source : String, path : String, constructors : Set(String), functions : Set(String)) : Array(Invocation)
    result = [] of Invocation
    TS.parse_js_family(source, path) do |root|
      TS.walk(root) do |node|
        constructor = TS.node_type(node) == "new_expression"
        next unless constructor || TS.node_type(node) == "call_expression"
        callee = TS.field(node, constructor ? "constructor" : "function") || next
        name = identifier(callee, source) || next
        next unless (constructor ? constructors : functions).includes?(name)
        args = arguments(node)
        lists = {} of Int32 => Array(String)
        args.each_with_index do |arg, index|
          if entries = route_list(arg, source)
            lists[index] = entries
          end
        end
        result << Invocation.new(name, constructor, args.map { |arg| TS.node_text(arg, source) }, lists)
      end
    end
    result
  end

  def default_class_name(source : String, path : String) : String?
    TS.parse_js_family(source, path) do |root|
      if value = default_export(root, source)
        return identifier(value, source) || TS.field(value, "name").try { |name| TS.node_text(name, source) }
      end
    end
    nil
  end

  def classes(source : String, path : String, *, read_sites : Bool = false) : Array(RouteClass)
    result = [] of RouteClass
    TS.parse_js_family(source, path) do |root|
      exported = default_export(root, source)
      exported_name = exported.try { |value| identifier(value, source) || TS.field(value, "name").try { |name| TS.node_text(name, source) } }
      exported_router = member(exported, "router", source).try { |instance| instance_class(instance, source) }
      TS.walk(root) do |node|
        next unless TS.node_type(node) == "class_declaration"
        name = TS.field(node, "name").try { |part| TS.node_text(part, source) } || next
        body = TS.field(node, "body") || next
        fields = route_fields(body, source)
        router = fields["router"]? || next
        callee = TS.field(router, "function") || next
        next unless TS.node_type(router) == "call_expression" && TS.node_text(callee, source).in?("Router", "express.Router")
        route_path = fields["path"]?.try do |value|
          prefix = Noir::JSMountPrefix.read(TS.node_text(value, source), {} of String => String)
          prefix if prefix.starts_with?('/') && !Noir::JSMountPrefix.marked?(prefix)
        end
        sites = read_sites ? router_sites(body, source) : [] of Range(Int32, Int32)
        result << RouteClass.new(name, exported_name == name, exported_router == name, route_path, sites)
      end
    end
    result
  end

  private def default_export(root : Node, source : String) : Node?
    TS.each_named_child(root) do |statement|
      next unless TS.node_type(statement) == "export_statement"
      next unless TS.node_text(statement, source).matches?(/\Aexport\s+default\b/)
      return TS.field(statement, "value") || TS.field(statement, "declaration")
    end
    nil
  end

  private def route_fields(body : Node, source : String) : Hash(String, Node)
    fields = {} of String => Node
    TS.each_named_child(body) do |field|
      if TS.node_type(field).in?("public_field_definition", "field_definition")
        key = TS.field(field, "name") || TS.field(field, "property") || next
        name = TS.node_text(key, source)
        if name.in?("router", "path") && (value = TS.field(field, "value"))
          fields[name] = value
        end
      elsif TS.node_type(field) == "method_definition" && TS.field(field, "name").try { |name| TS.node_text(name, source) } == "constructor"
        statements = TS.field(field, "body") || next
        TS.each_named_child(statements) do |statement|
          next unless TS.node_type(statement) == "expression_statement"
          assignment = TS.first_named_child(statement) || next
          next unless TS.node_type(assignment) == "assignment_expression"
          target = TS.field(assignment, "left") || next
          {"router", "path"}.each do |name|
            receiver = member(target, name, source) || next
            next unless TS.node_type(receiver) == "this"
            if value = TS.field(assignment, "right")
              fields[name] = value
            end
          end
        end
      end
    end
    fields
  end

  # A chained link starts at its own verb, but belongs to the original router.
  private def router_sites(body : Node, source : String) : Array(Range(Int32, Int32))
    sites = [] of Range(Int32, Int32)
    TS.walk(body) do |node|
      next unless TS.node_type(node) == "call_expression"
      receiver = TS.field(node, "function").try { |function| TS.field(function, "object") } || next
      args = TS.field(node, "arguments") || next
      first = if TS.node_type(receiver) == "call_expression"
                LibTreeSitter.ts_node_end_byte(receiver).to_i
              else
                LibTreeSitter.ts_node_start_byte(receiver).to_i
              end
      while TS.node_type(receiver) == "call_expression"
        inner = TS.field(receiver, "function").try { |function| TS.field(function, "object") } || break
        receiver = inner
      end
      object = member(receiver, "router", source) || next
      next unless TS.node_type(object) == "this"
      sites << (first..LibTreeSitter.ts_node_start_byte(args).to_i)
    end
    sites
  end

  private def arguments(call : Node) : Array(Node)
    result = [] of Node
    TS.field(call, "arguments").try { |args| TS.each_named_arg(args) { |arg| result << arg } }
    result
  end

  private def member(node : Node?, name : String, source : String) : Node?
    return unless node && TS.node_type(node) == "member_expression"
    return unless TS.field(node, "property").try { |property| TS.node_text(property, source) } == name
    TS.field(node, "object")
  end

  private def identifier(node : Node, source : String) : String?
    TS.node_text(node, source) if TS.node_type(node) == "identifier"
  end

  private def parameters(callable : Node, source : String) : Array(Parameter)
    if single = TS.field(callable, "parameter")
      return [Parameter.new(TS.node_text(single, source), 0, nil)]
    end
    result = [] of Parameter
    if params = TS.field(callable, "parameters")
      index = 0
      TS.each_named_arg(params) do |param|
        name = TS.field(param, "pattern") || TS.field(param, "left") || param
        default = TS.field(param, "value") || TS.field(param, "right")
        if key = identifier(name, source)
          result << Parameter.new(key, index, default.try { |value| TS.node_text(value, source) })
        end
        index += 1
      end
    end
    result
  end

  private def callable_owner(node : Node) : Node?
    while parent = TS.parent(node)
      return parent if TS.node_type(parent).in?("arrow_function", "function_expression", "function_declaration", "method_definition")
      node = parent
    end
  end

  private def loop_owner(node : Node, source : String) : Tuple(String?, Bool, Array(Parameter))
    empty = {nil, false, [] of Parameter}
    callable = callable_owner(node) || return empty
    name = TS.field(callable, "name").try { |field| TS.node_text(field, source) } || return empty
    if TS.node_type(callable) == "function_declaration"
      return {name, false, parameters(callable, source)}
    end
    return empty unless TS.node_type(callable) == "method_definition"
    body = TS.parent(callable) || return empty
    owner = TS.parent(body).try { |klass| TS.field(klass, "name") }.try { |field| TS.node_text(field, source) } || return empty
    return {owner, true, parameters(callable, source)} if name == "constructor"

    # The starter calls a method with the constructor's route array and prefix.
    TS.each_named_child(body) do |method|
      next unless TS.node_type(method) == "method_definition"
      next unless TS.field(method, "name").try { |field| TS.node_text(field, source) } == "constructor"
      statements = TS.field(method, "body") || next
      outer = parameters(method, source)
      inner = parameters(callable, source)
      TS.each_named_child(statements) do |statement|
        next unless TS.node_type(statement) == "expression_statement"
        call = TS.first_named_child(statement) || next
        next unless TS.node_type(call) == "call_expression"
        receiver = member(TS.field(call, "function"), name, source) || next
        next unless TS.node_type(receiver) == "this"
        args = arguments(call)
        bindings = inner.compact_map do |parameter|
          argument = args[parameter.index]? || next
          binding = outer.find { |entry| entry.name == identifier(argument, source) } || next
          Parameter.new(parameter.name, binding.index, binding.default)
        end
        return {owner, true, bindings}
      end
    end
    empty
  end

  private def route_list(expression : Node, source : String) : Array(String)?
    expression = TS.unwrap_expression(expression)
    if name = identifier(expression, source)
      expression = local_initializer(expression, name, source) || return
    end
    return unless TS.node_type(expression) == "array"
    classes = [] of String
    TS.each_named_arg(expression) do |entry|
      if name = instance_class(entry, source)
        classes << name
      end
    end
    classes.uniq
  end

  private def instance_class(entry : Node, source : String) : String?
    entry = TS.unwrap_expression(entry)
    if name = identifier(entry, source)
      entry = local_initializer(entry, name, source) || return
    end
    case TS.node_type(entry)
    when "new_expression"
      TS.field(entry, "constructor").try { |class_name| identifier(class_name, source) }
    when "call_expression"
      resolved_class(entry, source)
    end
  end

  # The starter uses both class tokens and same-named string tokens. A
  # generic type alone does not identify the class registered for a token.
  private def resolved_class(call : Node, source : String) : String?
    return unless member(TS.field(call, "function"), "resolve", source)
    args = arguments(call)
    return unless args.size == 1
    token = args.first
    if name = identifier(token, source)
      return name
    end
    return unless TS.node_type(token) == "string"

    types = TS.field(call, "type_arguments") || return
    return unless TS.named_arg_count(types) == 1
    type = TS.first_named_arg(types) || return
    return unless TS.node_type(type) == "type_identifier"
    name = TS.node_text(type, source)
    name if decode_string(token, source) == name
  end

  private def local_initializer(node : Node, name : String, source : String) : Node?
    offset = LibTreeSitter.ts_node_start_byte(node)
    while parent = TS.parent(node)
      kind = TS.node_type(parent)
      if kind.in?("program", "statement_block")
        TS.each_named_child(parent) do |statement|
          break if LibTreeSitter.ts_node_start_byte(statement) >= offset
          next unless TS.node_type(statement).in?("lexical_declaration", "variable_declaration")
          TS.each_named_child(statement) do |binding|
            variable = TS.field(binding, "name") || next
            next unless identifier(variable, source) == name
            return TS.field(binding, "value") if TS.node_text(statement, source).starts_with?("const")
            return
          end
        end
      elsif kind.in?("arrow_function", "function_expression", "function_declaration", "method_definition")
        return if parameters(parent, source).any? { |parameter| parameter.name == name }
      end
      node = parent
    end
  end
end
