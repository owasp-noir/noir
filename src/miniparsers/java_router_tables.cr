# Summarize a collection while the caller's tree is still available.
# Keep the same argument parts and size limits as inline router arguments.
class Noir::JavaRouterComposition
  private MUTABLE_LIST = /\A(?:java\.util\.)?(?:ArrayList|LinkedList)\s*(?:<\s*(?:(?:java\.lang\.)?String\s*)?>)?\z/

  private def collect_table(node : Node, names : Array(String), source : String, parser : Predicates, depth = 0) : Table?
    return if depth > Predicates::MAX_DEPTH
    node = TS.unwrap_expression(node)
    case TS.java_node_type(node)
    when "array_creation_expression"
      type = TS.field(node, "type") || return
      return unless TS.node_text(type, source).in?("String", "java.lang.String")
      items = TS.field(node, "value") || return
      kind = :array
    when "array_initializer"
      items = node
      kind = :array
    when "object_creation_expression"
      return unless list_constructor?(node, source)
      args = TS.field(node, "arguments") || return
      return Table.new(:list, [] of Argument) if TS.named_arg_count(args).zero?
      return copy_list(args, names, source, parser, depth)
    when "method_invocation"
      receiver = TS.field(node, "object") || return
      method = TS.field(node, "name") || return
      owner = TS.node_text(receiver, source).lchop("java.util.")
      items = TS.field(node, "arguments") || return
      case {owner, TS.node_text(method, source)}
      when {"List", "of"}, {"Arrays", "asList"}
      when {"List", "copyOf"}
        return copy_list(items, names, source, parser, depth)
      when {"Collections", "singletonList"}
        return unless TS.named_arg_count(items) == 1
      when {"Collections", "emptyList"}
        return unless TS.named_arg_count(items).zero?
      else
        return
      end
      kind = :list
    else
      return
    end

    values = [] of Argument
    TS.each_named_arg(items) do |item|
      return if values.size >= Predicates::MAX_BRANCHES
      parts = Argument.new
      return unless collect_parts(item, names, source, parser, parts, 0)
      values << parts
    end
    Table.new(kind, values)
  end

  private def copy_list(args : Node, names : Array(String), source : String, parser : Predicates, depth : Int32) : Table?
    return unless TS.named_arg_count(args) == 1
    input = TS.unwrap_expression(TS.first_named_arg(args) || return)
    table = if TS.node_type?(input, "identifier")
              local_table(input, names, source, parser, depth + 1)
            else
              collect_table(input, names, source, parser, depth + 1)
            end
    table if table && table.kind == :list
  end

  private def list_constructor?(node : Node, source : String) : Bool
    type = TS.field(node, "type") || return false
    return false unless TS.node_text(type, source).matches?(MUTABLE_LIST)
    TS.each_named_child(node) { |child| return false if TS.node_type?(child, "class_body") }
    true
  end

  # Replay writes up to the router call or an explicit copy in the same
  # block. A second use in that statement could change the input first.
  # Never follow a bare local initializer: that would alias the list.
  private def local_table(use : Node, names : Array(String), source : String, parser : Predicates, depth = 0) : Table?
    return if depth > Predicates::MAX_DEPTH
    decl = Noir::JavaLoopBinding.declaration(use, source) || return
    return unless TS.node_type?(decl, "variable_declarator")
    statement = TS.parent(decl) || return
    return unless TS.node_type?(statement, "local_variable_declaration")
    # A sibling declarator can alias or mutate this collection.
    TS.each_named_arg(statement) do |child|
      next unless TS.node_type?(child, "variable_declarator")
      return unless LibTreeSitter.ts_node_start_byte(child) == LibTreeSitter.ts_node_start_byte(decl)
    end
    block = TS.parent(statement) || return
    return unless TS.node_type?(block, "block")
    initializer = TS.unwrap_expression(TS.field(decl, "value") || return)
    return if TS.node_type?(initializer, "identifier")
    table = collect_table(initializer, names, source, parser, depth + 1) || return
    name = TS.node_text(use, source)
    position = LibTreeSitter.ts_node_start_byte(use)
    TS.each_named_arg(block) do |line|
      next if LibTreeSitter.ts_node_end_byte(line) <= LibTreeSitter.ts_node_end_byte(statement)
      if LibTreeSitter.ts_node_end_byte(line) > position
        return unless TS.java_node_type(line).in?("return_statement", "local_variable_declaration", "expression_statement")
        return unless LibTreeSitter.ts_node_start_byte(line) <= position
        return table unless reads_name?(line, name, source, position)
        return
      end
      next unless reads_name?(line, name, source)
      return unless TS.node_type?(initializer, "object_creation_expression")
      return unless append_to_list(line, name, table, names, source, parser, depth)
    end
    nil
  end

  private def reads_name?(node : Node, name : String, source : String, except : UInt32? = nil) : Bool
    found = false
    TS.walk(node) do |child|
      next if found || !TS.node_type?(child, "identifier") || LibTreeSitter.ts_node_start_byte(child) == except
      found = TS.node_text(child, source) == name
    end
    found
  end

  private def append_to_list(line : Node, name : String, table : Table, names : Array(String), source : String, parser : Predicates, depth : Int32) : Bool
    return false unless TS.node_type?(line, "expression_statement")
    call = TS.first_named_arg(line) || return false
    return false unless TS.node_type?(call, "method_invocation")
    receiver = TS.field(call, "object") || return false
    return false unless TS.node_text(receiver, source) == name
    args = TS.field(call, "arguments") || return false
    return false unless TS.named_arg_count(args) == 1
    method = TS.field(call, "name") || return false
    case TS.node_text(method, source)
    when "add"
      return false if table.items.size >= Predicates::MAX_BRANCHES
      item = TS.first_named_arg(args) || return false
      parts = Argument.new
      return false unless collect_parts(item, names, source, parser, parts, 0)
      table.items << parts
    when "addAll"
      other = copy_list(args, names, source, parser, depth) || return false
      return false if table.items.size + other.items.size > Predicates::MAX_BRANCHES
      table.items.concat(other.items)
    else
      return false
    end
    true
  end
end
