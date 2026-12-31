require "../ext/tree_sitter/tree_sitter"
require "./rust_cfg"

# A lexical index for local router bindings. Keep it inside parse_rust:
# its values borrow the tree. Only blocks with lookups are indexed, and
# only their direct statements participate in the scope.
class Noir::RustBindings
  record Binding, id : Int32, visible_from : Int32, value : LibTreeSitter::TSNode?
  private alias Scope = Hash(String, Array(Binding))
  # true marks a value defined in the block; false marks a use binding
  # that the framework's import resolver must still be allowed to inspect.
  private alias ItemNames = Hash(String, Bool)
  private record BlockIndex, bindings : Scope, item_names : ItemNames?

  @blocks = {} of Int32 => BlockIndex

  def initialize(@source : String, @test_regions : Array(Tuple(Int32, Int32)), *, @immutable_only = false)
  end

  def lookup(identifier : LibTreeSitter::TSNode) : Binding?
    return unless TreeSitter.rust_node_type(identifier) == "identifier"
    name = TreeSitter.node_text(identifier, @source).lchop("r#")
    position = LibTreeSitter.ts_node_start_byte(identifier).to_i
    cursor = identifier
    while parent = lexical_parent(cursor)
      case TreeSitter.rust_node_type(parent)
      when "function_item"
        return
      when "block"
        index = block_index(parent)
        if entries = index.bindings[name]?
          # In let api = api.method() the RHS still sees the previous api.
          limit = entries.bsearch_index { |entry| entry.visible_from > position } || entries.size
          return entries[limit - 1] if limit > 0
        end
        # Items are visible throughout their block, including before the
        # declaration. They must stop resolution to an outer initializer.
        return if index.item_names.try(&.has_key?(name))
      when "closure_expression"
        return if shadows?(TreeSitter.field(parent, "parameters"), name)
      when "for_expression"
        return if TreeSitter.field(parent, "body") == cursor && shadows?(TreeSitter.field(parent, "pattern"), name)
      when "match_arm"
        return if shadows?(TreeSitter.field(parent, "pattern"), name)
      when "if_expression", "while_expression"
        if TreeSitter.rust_node_type(cursor) == "block" && (condition = TreeSitter.field(parent, "condition"))
          return if shadows?(TreeSitter.field(condition, "pattern"), name)
        end
      end
      cursor = parent
    end
    nil
  end

  # An unresolved local value must not be mistaken for a module import.
  # Pattern bindings have no initializer available to the route decoder.
  def locally_bound?(identifier : LibTreeSitter::TSNode) : Bool
    return false unless TreeSitter.rust_node_type(identifier) == "identifier"
    return true if lookup(identifier)
    name = TreeSitter.node_text(identifier, @source).lchop("r#")
    cursor = identifier
    while parent = lexical_parent(cursor)
      case TreeSitter.rust_node_type(parent)
      when "block"
        if names = block_index(parent).item_names
          locally_defined = names[name]?
          return locally_defined unless locally_defined.nil?
        end
      when "function_item"
        return shadows?(TreeSitter.field(parent, "parameters"), name)
      when "closure_expression"
        return true if shadows?(TreeSitter.field(parent, "parameters"), name)
      when "for_expression"
        return true if TreeSitter.field(parent, "body") == cursor && shadows?(TreeSitter.field(parent, "pattern"), name)
      when "match_arm"
        return true if shadows?(TreeSitter.field(parent, "pattern"), name)
      when "if_expression", "while_expression"
        if TreeSitter.rust_node_type(cursor) == "block" && (condition = TreeSitter.field(parent, "condition"))
          return true if shadows?(TreeSitter.field(condition, "pattern"), name)
        end
      end
      cursor = parent
    end
    false
  end

  private def block_index(block : LibTreeSitter::TSNode) : BlockIndex
    @blocks[LibTreeSitter.ts_node_start_byte(block).to_i] ||= index_block(block)
  end

  private record LexicalScope, node : LibTreeSitter::TSNode, parent : Int32?,
    start : UInt32, finish : UInt32

  private alias ScopeNodeKey = Tuple(Pointer(Void), UInt32, UInt16)
  @scope_numbers = {} of ScopeNodeKey => Int32
  @lexical_scopes = [] of LexicalScope
  @scope_order : Array(Int32)?

  # Index lexical scopes once without repeatedly climbing long expression
  # chains. Retain only scope nodes, all borrowed from the current parse.
  def lexical_parent(node : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
    order = @scope_order || index_lexical_scopes(LibTreeSitter.ts_tree_root_node(node.tree.as(LibTreeSitter::TSTree)))
    start = LibTreeSitter.ts_node_start_byte(node)
    finish = LibTreeSitter.ts_node_end_byte(node)
    if index = @scope_numbers[{node.id, start, LibTreeSitter.ts_node_symbol(node)}]?
      return @lexical_scopes[index].parent.try { |parent| @lexical_scopes[parent].node }
    end
    limit = order.bsearch_index { |i| @lexical_scopes[i].start > start } || order.size
    index = limit > 0 ? order[limit - 1] : nil
    while index
      scope = @lexical_scopes[index]
      return scope.node if scope.finish >= finish && scope.node != node
      index = scope.parent
    end
    nil
  end

  private def index_lexical_scopes(root : LibTreeSitter::TSNode) : Array(Int32)
    stack = [{root, nil.as(Int32?)}]
    while entry = stack.pop?
      node, parent = entry
      case TreeSitter.rust_node_type(node)
      when "function_item", "block", "closure_expression", "for_expression", "match_arm",
           "if_expression", "else_clause", "while_expression", "source_file", "mod_item", "declaration_list"
        index = @lexical_scopes.size
        @scope_numbers[{node.id, LibTreeSitter.ts_node_start_byte(node), LibTreeSitter.ts_node_symbol(node)}] = index
        @lexical_scopes << LexicalScope.new(node, parent,
          LibTreeSitter.ts_node_start_byte(node), LibTreeSitter.ts_node_end_byte(node))
        parent = index
      end
      TreeSitter.each_named_child(node) { |child| stack << {child, parent} }
    end
    @scope_order = (0...@lexical_scopes.size).to_a.sort_by! do |i|
      scope = @lexical_scopes[i]
      {scope.start, -scope.finish.to_i64, i}
    end
  end

  # Resolve aliases at their own declaration sites. Bound work on generated
  # chains and leave unsupported expressions to the framework decoder.
  def resolve(node : LibTreeSitter::TSNode) : LibTreeSitter::TSNode
    32.times do
      case TreeSitter.rust_node_type(node)
      when "identifier"
        node = lookup(node).try(&.value) || break
      when "parenthesized_expression"
        node = TreeSitter.first_named_arg(node) || break
      else
        break
      end
    end
    node
  end

  private def index_block(block : LibTreeSitter::TSNode) : BlockIndex
    scope = Scope.new
    names = nil.as(ItemNames?)
    TreeSitter.each_named_child(block) do |statement|
      start = LibTreeSitter.ts_node_start_byte(statement).to_i
      next if RustCfg.region_contains_byte?(start, @test_regions)
      case TreeSitter.rust_node_type(statement)
      when "const_item", "static_item", "function_item", "struct_item"
        # Only unit and tuple struct constructors inhabit the value
        # namespace. A named-field struct cannot hide a router value.
        if TreeSitter.rust_node_type(statement) == "struct_item" && (body = TreeSitter.field(statement, "body"))
          next if TreeSitter.rust_node_type(body) == "field_declaration_list"
        end
        if name = TreeSitter.field(statement, "name")
          names = add_item_name(names, TreeSitter.node_text(name, @source).lchop("r#"))
        end
        next
      when "use_declaration"
        if argument = TreeSitter.field(statement, "argument")
          each_local_import(argument) { |name| names = add_item_name(names, name, false) }
        end
        next
      when "let_declaration"
      else
        next
      end
      pattern = TreeSitter.field(statement, "pattern") || next
      value = TreeSitter.field(statement, "value") if TreeSitter.rust_node_type(pattern) == "identifier"
      # A reassignment can replace the initializer. Keep the shadow even
      # when a consumer cannot safely use that initial value.
      if @immutable_only && value
        TreeSitter.each_named_child(statement) do |child|
          value = nil if TreeSitter.rust_node_type(child) == "mutable_specifier"
        end
      end
      entry = Binding.new(start, LibTreeSitter.ts_node_end_byte(statement).to_i, value)
      # Destructuring hides an outer name without giving it the entire RHS.
      RustBindings.each_pattern_binding(pattern, @source) { |name| (scope[name] ||= [] of Binding) << entry }
    end
    BlockIndex.new(scope, names)
  end

  private def add_item_name(names : ItemNames?, name : String, locally_defined : Bool = true) : ItemNames
    items = names || ItemNames.new
    items[name] = locally_defined unless items[name]? == true
    items
  end

  private def shadows?(pattern : LibTreeSitter::TSNode?, name : String) : Bool
    RustBindings.pattern_binds?(pattern, @source, name)
  end

  def self.pattern_binds?(pattern : LibTreeSitter::TSNode?, source : String, name : String) : Bool
    return false unless pattern
    name = name.lchop("r#")
    found = false
    each_pattern_binding(pattern, source) { |local| found = true if local == name }
    found
  end

  # Shared by scope resolution and request-method branch narrowing. Field
  # labels and type paths are not bindings; raw spelling does not change a name.
  def self.each_pattern_binding(pattern : LibTreeSitter::TSNode, source : String, &block : String ->)
    case TreeSitter.rust_node_type(pattern)
    when "identifier", "shorthand_field_identifier"
      yield TreeSitter.node_text(pattern, source).lchop("r#")
    when "parameter", "field_pattern"
      if inner = TreeSitter.field(pattern, "pattern") || TreeSitter.field(pattern, "name")
        each_pattern_binding(inner, source, &block)
      end
    when "parameters", "closure_parameters", "match_pattern", "tuple_pattern", "tuple_struct_pattern",
         "struct_pattern", "slice_pattern", "ref_pattern", "reference_pattern", "mut_pattern",
         "captured_pattern", "or_pattern"
      type = TreeSitter.field(pattern, "type")
      TreeSitter.each_named_child(pattern) do |child|
        each_pattern_binding(child, source, &block) unless child == type
      end
    end
  end

  private def each_local_import(node : LibTreeSitter::TSNode, prefix : String? = nil, &block : String ->)
    case TreeSitter.rust_node_type(node)
    when "use_as_clause"
      if name = TreeSitter.field(node, "alias")
        text = TreeSitter.node_text(name, @source).lchop("r#")
        yield text unless text == "_"
      end
    when "scoped_use_list"
      path = TreeSitter.field(node, "path")
      name = path.try do |value|
        text = RustCodeView.byte_view(TreeSitter.node_text(value, @source), comments_only: true).gsub(/\s+/, "")
        text.rpartition("::")[2].lchop("r#")
      end
      TreeSitter.field(node, "list").try { |list| each_local_import(list, name, &block) }
    when "use_list"
      TreeSitter.each_named_child(node) { |child| each_local_import(child, prefix, &block) }
    when "scoped_identifier"
      TreeSitter.field(node, "name").try { |name| yield TreeSitter.node_text(name, @source).lchop("r#") }
    when "identifier"
      yield TreeSitter.node_text(node, @source).lchop("r#")
    when "self"
      yield prefix if prefix
    end
  end
end
