require "../ext/tree_sitter/tree_sitter"
require "./rust_bindings"
require "./rust_string_literal"

# Recognize prefix-preserving Rocket route transformations. Only follow
# single-expression helpers in this file. All nodes borrow the current tree.
class Noir::RustRocketBase
  private alias Node = LibTreeSitter::TSNode
  private record Helper, params : Array(String), body : Node

  @helpers = {} of String => Helper
  @ambiguous = Set(String).new

  def initialize(root : Node, @source : String, regions : Array(Tuple(Int32, Int32)), @bindings : RustBindings)
    seen = Set(String).new
    TreeSitter.each_named_child(root) do |item|
      next unless TreeSitter.node_type(item) == "function_item"
      next if RustCfg.region_contains_byte?(LibTreeSitter.ts_node_start_byte(item).to_i, regions)
      name = TreeSitter.field(item, "name") || next
      key = text(name)
      unless seen.add?(key)
        @ambiguous << key
        next
      end
      body = TreeSitter.field(item, "body") || next
      params = TreeSitter.field(item, "parameters") || next
      next unless TreeSitter.named_arg_count(params) == 2 && TreeSitter.named_arg_count(body) == 1
      names = [] of String
      TreeSitter.each_named_arg(params) do |arg|
        pattern = TreeSitter.field(arg, "pattern") || next
        names << text(pattern) if TreeSitter.node_type(pattern) == "identifier"
      end
      expr = TreeSitter.first_named_arg(body) || next
      @helpers[key] = Helper.new(names, expr) if names.size == 2
    end
  end

  # A mapped list is either an iterator chain or a call that passes
  # routes![...] and a literal prefix to an iterator helper.
  def mapped_list(call : Node) : Tuple(Node, String)?
    return unless TreeSitter.node_type(call) == "call_expression"
    return if TreeSitter.node_has_error?(call)
    if helper = local_helper(call)
      args = arguments(call)
      return unless args.size == 2
      index = args.index { |arg| TreeSitter.node_type(arg) == "macro_invocation" } || return
      prefix = literal(args[1 - index]) || return
      vector, mapper = iterator(helper.body) || return
      return unless text(vector) == helper.params[index]
      return unless maps_prefix?(mapper, helper.params[1 - index])
      {args[index], prefix}
    else
      vector, mapper = iterator(call) || return
      return unless TreeSitter.node_type(vector) == "macro_invocation"
      param, body = closure(mapper) || return
      receiver, arg = prepend(body) || return
      return unless text(receiver) == param
      {vector, literal(arg) || return}
    end
  end

  private def iterator(call : Node) : Tuple(Node, Node)?
    map, _ = method_call(call, "collect", 0) || return
    iter, args = method_call(map, "map", 1) || return
    vector, _ = method_call(iter, "into_iter", 0) || return
    {vector, args.first}
  end

  private def maps_prefix?(mapper : Node, prefix : String) : Bool
    route, body = closure(mapper) || return false
    return false if route == prefix
    if helper = local_helper(body)
      args = arguments(body)
      return false unless args.size == 2
      index = args.index { |arg| text(arg) == route } || return false
      return false unless text(args[1 - index]) == prefix
      route, prefix = helper.params[index], helper.params[1 - index]
      body = helper.body
    end
    receiver, arg = prepend(body) || return false
    text(receiver) == route && text(arg) == prefix
  end

  # A manual route can also be rebased before it enters a vector.
  def rebased_route(node : Node) : Tuple(Node, String)?
    receiver, arg = prepend(node) || return
    {receiver, literal(arg) || return}
  end

  private def prepend(body : Node) : Tuple(Node, Node)?
    if pair = method_call(body, "rebase", 1)
      return {pair[0], pair[1].first}
    end
    mapped, _ = method_call(body, "unwrap", 0) || return
    receiver, args = method_call(mapped, "map_base", 1) || return
    base, format = closure(args.first) || return
    return unless TreeSitter.node_type(format) == "macro_invocation"
    name = TreeSitter.field(format, "macro") || return
    return unless text(name).in?("format", "std::format")
    TreeSitter.each_named_child(format) do |child|
      next unless TreeSitter.node_type(child) == "token_tree"
      prefix = format_prefix(child, base) || return
      return {receiver, prefix}
    end
    nil
  end

  # The only accepted format is `format!("{}{}", prefix, old_base)`.
  # Check punctuation as well, so expressions cannot look like identifiers.
  private def format_prefix(tree : Node, base : String) : Node?
    tokens = [] of Node
    LibTreeSitter.ts_node_child_count(tree).times do |index|
      child = LibTreeSitter.ts_node_child(tree, index)
      next if TreeSitter.node_type(child).in?("line_comment", "block_comment")
      tokens << child
      return if tokens.size > 8
    end
    return unless tokens.size.in?(7, 8) && text(tokens.first) == "(" && text(tokens.last) == ")"
    return unless text(tokens[2]) == "," && text(tokens[4]) == ","
    return if tokens.size == 8 && text(tokens[6]) != ","
    return unless RustStringLiteral.from_node(tokens[1], @source) == "{}{}"
    return unless text(tokens[5]) == base && text(tokens[3]) != base
    tokens[3]
  end

  private def local_helper(call : Node) : Helper?
    fn = TreeSitter.field(call, "function") || return
    return unless TreeSitter.node_type(fn).in?("identifier", "scoped_identifier")
    ref = text(fn)
    name = ref.split("::").last
    return unless @helpers.has_key?(name)
    return if @bindings.lookup(fn)
    depth = 0
    cursor = call
    while cursor = TreeSitter.parent(cursor)
      depth += 1 if TreeSitter.node_type(cursor) == "mod_item"
    end
    return unless ref == "super::" * depth + name || (depth == 0 && ref == "self::#{name}")
    @helpers[name]? unless @ambiguous.includes?(name)
  end

  private def closure(node : Node) : Tuple(String, Node)?
    return unless TreeSitter.node_type(node) == "closure_expression"
    params = TreeSitter.field(node, "parameters") || return
    return unless TreeSitter.named_arg_count(params) == 1
    param = TreeSitter.first_named_arg(params) || return
    return unless TreeSitter.node_type(param) == "identifier"
    {text(param), TreeSitter.field(node, "body") || return}
  end

  private def method_call(node : Node, name : String, count : Int32) : Tuple(Node, Array(Node))?
    fn = TreeSitter.field(node, "function") || return
    field = TreeSitter.field(fn, "field") || return
    return unless text(field) == name
    args = arguments(node)
    return unless args.size == count
    {TreeSitter.field(fn, "value") || return, args}
  end

  private def arguments(node : Node) : Array(Node)
    result = [] of Node
    if args = TreeSitter.field(node, "arguments")
      TreeSitter.each_named_arg(args) { |arg| result << arg }
    end
    result
  end

  private def literal(node : Node) : String?
    value = RustStringLiteral.from_node(@bindings.resolve(node), @source) || return
    value if value.starts_with?('/') && !value.includes?('?')
  end

  private def text(node : Node) : String
    TreeSitter.node_text(node, @source)
  end
end
