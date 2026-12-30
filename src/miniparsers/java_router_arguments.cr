# Keep each call's arguments and enclosing prefixes together. Independent
# sets of values would invent combinations when a helper is mounted twice.
class Noir::JavaRouterComposition
  private record Slot, name : String
  private alias Argument = Array(String | Slot)
  private record Parameter, name : String, kind : Symbol
  private record Table, kind : Symbol, items : Array(Argument)
  private record Call, caller : Key, arguments : Array(Argument | Table), prefixes : Array(Branch)
  record Invocation, values : Hash(String, String), prefixes : Array(Branch), tables : Hash(String, Array(String))? = nil

  # Calls from a top-level, unmounted router have no outer bindings.
  private ROOT_CALLER = Invocation.new({} of String => String, [Branch.new])

  @signatures = {} of Key => Array(Parameter)?
  @calls = {} of Key => Array(Call)
  @instances = {} of Key => Array(Invocation)

  private def add_signature(method : Node, scope : Scope)
    name = TS.field(method, "name") || return
    return unless @argument_names.includes?(TS.node_text(name, scope.source))
    key = scope.router(method, allow_arguments: true) || return
    params = TS.field(method, "parameters") || return
    arity = TS.named_arg_count(params)
    return if arity.zero?
    # Reserve even unsupported signatures so an overload cannot borrow
    # another method's parameter names.
    duplicate = @signatures.has_key?(key)
    @signatures[key] = nil
    return if duplicate || arity > Predicates::MAX_DEPTH
    body = TS.field(method, "body") || return
    parameters = [] of Parameter
    TS.each_named_arg(params) do |param|
      return unless TS.node_type?(param, "formal_parameter")
      type = TS.field(param, "type") || return
      text = TS.node_text(type, scope.source)
      if dimensions = TS.field(param, "dimensions")
        text += TS.node_text(dimensions, scope.source)
      end
      kind = case text
             when "String", "java.lang.String"                                  then :string
             when /\A(?:java\.lang\.)?String\s*\[\s*\]\z/                       then :array
             when /\A(?:java\.util\.)?List\s*<\s*(?:java\.lang\.)?String\s*>\z/ then :list
             else                                                                    return
             end
      id = TS.field(param, "name") || return
      parameters << Parameter.new(TS.node_text(id, scope.source), kind)
    end
    statement = TS.first_named_arg(body) || return
    unless TS.named_arg_count(body) == 1 && TS.node_type?(statement, "return_statement")
      return unless parameters.any? { |param| param.kind != :string }
      return unless builder_body?(body, scope.source)
      parameters.each do |param|
        return unless Noir::JavaLoopBinding.stable_parameter?(body, param.name, scope.source, param.kind != :string)
      end
    end
    @signatures[key] = parameters
  end

  # A collection helper may populate a builder in a loop before returning it.
  private def builder_body?(body : Node, source : String) : Bool
    returned = false
    TS.each_named_arg(body) do |statement|
      return false if returned
      case TS.java_node_type(statement)
      when "local_variable_declaration", "enhanced_for_statement", "expression_statement"
      when "return_statement"
        call = TS.first_named_arg(statement) || return false
        return false unless TS.node_type?(call, "method_invocation")
        return false unless TS.field(call, "name").try { |id| TS.node_text(id, source) } == "build"
        returned = true
      else
        return false
      end
    end
    returned
  end

  # Only follow a returned router or the router operand of a composition.
  # Ignore calls in predicates, handlers, and other argument positions.
  private def returned_router?(node : Node, source : String) : Bool
    while parent = TS.parent(node)
      case TS.java_node_type(parent)
      when "return_statement"
        return true
      when "parenthesized_expression"
      when "lambda_expression"
        params = TS.field(parent, "parameters") || return false
        return false unless TS.named_arg_count(params).zero? && TS.node_type?(params, "formal_parameters")
      when "argument_list", "method_invocation"
        receiver = TS.node_type?(parent, "method_invocation")
        call = receiver ? parent : (TS.parent(parent) || return false)
        name = TS.field(call, "name") || return false
        method = TS.node_text(name, source)
        if receiver
          return false unless method.in?("and", "andOther", "andRoute", "andNest", "build")
        else
          return false unless method.in?("and", "andOther", "add", "path", "nest", "andNest")
          count = TS.named_arg_count(parent)
          return false unless count == (method.in?("path", "nest", "andNest") ? 2 : 1)
          last = LibTreeSitter.ts_node_named_child(parent, (count - 1).to_u32)
          return false unless LibTreeSitter.ts_node_start_byte(node) == LibTreeSitter.ts_node_start_byte(last)
          parent = call
        end
      else
        return false
      end
      node = parent
    end
    false
  end

  private def add_router_call(node : Node, scope : Scope, parser : Predicates)
    list = TS.field(node, "arguments") || return
    return unless TS.named_arg_count(list).in?(1..Predicates::MAX_DEPTH)
    return unless returned_router?(node, scope.source)
    target = scope.reference(node, allow_arguments: true) || return
    method = scope.enclosing_method(node) || return
    caller = scope.router(method, allow_arguments: true) || return
    params = TS.field(method, "parameters") || return
    names = [] of String
    TS.each_named_arg(params) do |param|
      id = TS.field(param, "name") || return
      names << TS.node_text(id, scope.source)
    end
    args = [] of Argument | Table
    TS.each_named_arg(list) do |arg|
      node_arg = TS.node_type?(arg, "parenthesized_expression") ? TS.unwrap_expression(arg) : arg
      if TS.java_node_type(node_arg).in?("method_invocation", "array_creation_expression")
        args << (collect_table(node_arg, names, scope.source, parser) || return)
        next
      end
      parts = Argument.new
      return unless collect_parts(node_arg, names, scope.source, parser, parts, 0)
      args << parts
    end
    prefixes = enclosing_prefixes(node, node, scope.source, parser) { |text| parser.resolve_path(text) } || return
    (@calls[target] ||= [] of Call) << Call.new(caller, args, prefixes)
  end

  private def collect_table(node : Node, names : Array(String), source : String, parser : Predicates) : Table?
    if TS.node_type?(node, "array_creation_expression")
      type = TS.field(node, "type") || return
      return unless TS.node_text(type, source).in?("String", "java.lang.String")
      items = TS.field(node, "value") || return
      kind = :array
    else
      receiver = TS.field(node, "object") || return
      method = TS.field(node, "name") || return
      owner = TS.node_text(receiver, source).lchop("java.util.")
      return unless {owner, TS.node_text(method, source)}.in?({"List", "of"}, {"Arrays", "asList"})
      items = TS.field(node, "arguments") || return
      kind = :list
    end
    return if TS.named_arg_count(items) > Predicates::MAX_BRANCHES
    values = [] of Argument
    TS.each_named_arg(items) do |item|
      parts = Argument.new
      return unless collect_parts(item, names, source, parser, parts, 0)
      values << parts
    end
    Table.new(kind, values)
  end

  # Capture literals in the caller's scope and refer to its formals by
  # name. The source file and syntax tree can then be released.
  private def collect_parts(node : Node, names : Array(String), source : String, parser : Predicates, parts : Argument, depth : Int32) : Bool
    return false if depth > Predicates::MAX_DEPTH || parts.size >= Predicates::MAX_BRANCHES
    case TS.java_node_type(node)
    when "parenthesized_expression"
      inner = TS.first_named_arg(node) || return false
      collect_parts(inner, names, source, parser, parts, depth + 1)
    when "binary_expression"
      op = TS.field(node, "operator") || return false
      return false unless TS.node_text(op, source) == "+"
      left = TS.field(node, "left") || return false
      right = TS.field(node, "right") || return false
      collect_parts(left, names, source, parser, parts, depth + 1) &&
        collect_parts(right, names, source, parser, parts, depth + 1)
    when "identifier", "string_literal", "field_access"
      text = TS.node_text(node, source)
      parts << (names.includes?(text) ? Slot.new(text) : (parser.resolve_path(text) || return false))
      true
    else
      false
    end
  end

  def invocations(scope : Scope, root : Node, byte : Int32) : Array(Invocation)?
    return if @calls.empty?
    node = LibTreeSitter.ts_node_named_descendant_for_byte_range(root, byte.to_u32, (byte + 1).to_u32)
    method = scope.enclosing_method(node) || return
    key = scope.router(method, allow_arguments: true) || return
    return unless @signatures[key]? && @calls.has_key?(key)
    expand(key, Set(Key).new)
  end

  MAX_ARGUMENT_BYTES = 8192

  private def materialize(parts : Argument, parent : Invocation) : String?
    if parts.size == 1
      part = parts.first
      value = part.is_a?(Slot) ? parent.values[part.name]? : part
      return value if value && value.bytesize <= MAX_ARGUMENT_BYTES
      return
    end
    String.build do |io|
      parts.each do |part|
        fragment = part.is_a?(Slot) ? (parent.values[part.name]? || return) : part
        return if io.bytesize + fragment.bytesize > MAX_ARGUMENT_BYTES
        io << fragment
      end
    end
  end

  private def bind_call(link : Call, parameters : Array(Parameter), parent : Invocation) : Invocation?
    values = {} of String => String
    tables = nil
    link.arguments.each_with_index do |arg, i|
      param = parameters[i]
      if arg.is_a?(Table)
        return unless arg.kind == param.kind
        items = arg.items.map { |parts| materialize(parts, parent) || return }.uniq!
      elsif param.kind == :string
        values[param.name] = materialize(arg, parent) || return
        next
      else
        slot = arg.first?
        return unless arg.size == 1 && slot.is_a?(Slot)
        items = parent.tables.try(&.[slot.name]?) || return
      end
      (tables ||= {} of String => Array(String))[param.name] = items
    end
    prefixes = parent.prefixes.same?(ROOT_CALLER.prefixes) ? link.prefixes : Predicates.nest(parent.prefixes, link.prefixes)
    Invocation.new(values, prefixes, tables)
  end

  private def expand(key : Key, visiting : Set(Key)) : Array(Invocation)?
    if known = @instances[key]?
      return known
    end
    parameters = @signatures[key]? || return
    links = @calls[key]? || return
    return if visiting.size >= Predicates::MAX_DEPTH || !visiting.add?(key)
    result = [] of Invocation
    links.each do |link|
      if @signatures.has_key?(link.caller)
        parents = expand(link.caller, visiting) || return
      elsif @mounts.has_key?(link.caller)
        outer = resolve(link.caller, Set(Key).new) || return
        parents = {Invocation.new({} of String => String, outer)}
      else
        parents = {ROOT_CALLER}
      end
      parents.each do |parent|
        return if result.size >= Predicates::MAX_BRANCHES
        result << (bind_call(link, parameters, parent) || return)
      end
    end
    visiting.delete(key)
    @instances[key] = result.uniq!
  end
end
