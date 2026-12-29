# Keep each call's arguments and enclosing prefixes together. Independent
# sets of values would invent combinations when a helper is mounted twice.
class Noir::JavaRouterComposition
  private record Slot, name : String
  private alias Argument = Array(String | Slot)
  private record Call, caller : Key, arguments : Array(Argument), prefixes : Array(Branch)
  record Invocation, values : Hash(String, String), prefixes : Array(Branch)

  @signatures = {} of Key => Array(String)?
  @calls = {} of Key => Array(Call)
  @instances = {} of Key => Array(Invocation)

  private def add_signature(method : Node, scope : Scope)
    name = TS.field(method, "name") || return
    return unless @argument_names.includes?(TS.node_text(name, scope.source))
    key = scope.router(method, allow_arguments: true) || return
    params = TS.field(method, "parameters") || return
    return if TS.named_arg_count(params).zero?
    # Reserve even unsupported signatures so an overload cannot borrow
    # another method's parameter names.
    duplicate = @signatures.has_key?(key)
    @signatures[key] = nil
    return if duplicate
    # Reassigned formals and branching bodies need data-flow analysis.
    body = TS.field(method, "body") || return
    statement = TS.first_named_arg(body) || return
    return unless TS.named_arg_count(body) == 1 && TS.node_type?(statement, "return_statement")
    names = [] of String
    TS.each_named_arg(params) do |param|
      return unless TS.node_type?(param, "formal_parameter")
      type = TS.field(param, "type") || return
      return unless TS.node_text(type, scope.source).in?("String", "java.lang.String")
      id = TS.field(param, "name") || return
      names << TS.node_text(id, scope.source)
    end
    @signatures[key] = names
  end

  # Only follow a returned router or the router operand of a composition.
  # Ignore calls in predicates, handlers, and other argument positions.
  private def returned_router?(node : Node, source : String) : Bool
    while parent = TS.parent(node)
      case TS.node_type(parent)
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
    args = [] of Argument
    TS.each_named_arg(list) do |arg|
      parts = Argument.new
      return unless collect_parts(arg, names, scope.source, parser, parts, 0)
      args << parts
    end
    prefixes = enclosing_prefixes(node, node, scope.source, parser) { |text| parser.resolve_path(text) } || return
    (@calls[target] ||= [] of Call) << Call.new(caller, args, prefixes)
  end

  # Capture literals in the caller's scope and refer to its formals by
  # name. The source file and syntax tree can then be released.
  private def collect_parts(node : Node, names : Array(String), source : String, parser : Predicates, parts : Argument, depth : Int32) : Bool
    return false if depth > Predicates::MAX_DEPTH || parts.size >= Predicates::MAX_BRANCHES
    case TS.node_type(node)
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

  private def expand(key : Key, visiting : Set(Key)) : Array(Invocation)?
    if known = @instances[key]?
      return known
    end
    names = @signatures[key]? || return
    links = @calls[key]? || return
    return if visiting.size >= Predicates::MAX_DEPTH || !visiting.add?(key)
    result = [] of Invocation
    links.each do |link|
      if @signatures.has_key?(link.caller)
        parents = expand(link.caller, visiting) || return
      else
        outer = resolve(link.caller, Set(Key).new) || return
        parents = [Invocation.new({} of String => String, outer)]
      end
      parents.each do |parent|
        values = {} of String => String
        link.arguments.each_with_index do |parts, i|
          value = String.build do |io|
            parts.each do |part|
              fragment = part.is_a?(Slot) ? (parent.values[part.name]? || return) : part
              return if io.bytesize + fragment.bytesize > 8192
              io << fragment
            end
          end
          values[names[i]] = value
        end
        return if result.size >= Predicates::MAX_BRANCHES
        result << Invocation.new(values, Predicates.nest(parent.prefixes, link.prefixes))
      end
    end
    visiting.delete(key)
    @instances[key] = result.uniq!
  end
end
