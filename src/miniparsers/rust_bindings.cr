require "../ext/tree_sitter/tree_sitter"
require "./rust_cfg"

# A lexical index for local router bindings. Keep it inside parse_rust:
# its values borrow the tree. Only blocks with lookups are indexed, and
# only their direct statements participate in the scope.
class Noir::RustBindings
  record Binding, id : Int32, visible_from : Int32, value : LibTreeSitter::TSNode?
  private alias Scope = Hash(String, Array(Binding))

  @blocks = {} of Int32 => Scope

  def initialize(@source : String, @test_regions : Array(Tuple(Int32, Int32)), *, @immutable_only = false)
  end

  def lookup(identifier : LibTreeSitter::TSNode) : Binding?
    return unless TreeSitter.rust_node_type(identifier) == "identifier"
    name = TreeSitter.node_text(identifier, @source)
    position = LibTreeSitter.ts_node_start_byte(identifier).to_i
    cursor = identifier
    while parent = TreeSitter.parent(cursor)
      case TreeSitter.rust_node_type(parent)
      when "function_item"
        return
      when "block"
        scope = @blocks[LibTreeSitter.ts_node_start_byte(parent).to_i] ||= index_block(parent)
        if entries = scope[name]?
          # In let api = api.method() the RHS still sees the previous api.
          limit = entries.bsearch_index { |entry| entry.visible_from > position } || entries.size
          return entries[limit - 1] if limit > 0
        end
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

  private def index_block(block : LibTreeSitter::TSNode) : Scope
    scope = Scope.new
    TreeSitter.each_named_child(block) do |statement|
      next unless TreeSitter.rust_node_type(statement) == "let_declaration"
      start = LibTreeSitter.ts_node_start_byte(statement).to_i
      next if RustCfg.region_contains_byte?(start, @test_regions)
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
      each_binding(pattern) { |name| (scope[name] ||= [] of Binding) << entry }
    end
    scope
  end

  private def shadows?(pattern : LibTreeSitter::TSNode?, name : String) : Bool
    return false unless pattern
    found = false
    each_binding(pattern) { |local| found = true if local == name }
    found
  end

  private def each_binding(pattern : LibTreeSitter::TSNode, &block : String ->)
    case TreeSitter.rust_node_type(pattern)
    when "identifier", "shorthand_field_identifier"
      yield TreeSitter.node_text(pattern, @source)
    when "parameter", "field_pattern"
      if inner = TreeSitter.field(pattern, "pattern") || TreeSitter.field(pattern, "name")
        each_binding(inner, &block)
      end
    when "closure_parameters", "match_pattern", "tuple_pattern", "tuple_struct_pattern",
         "struct_pattern", "slice_pattern", "ref_pattern", "reference_pattern", "mut_pattern",
         "captured_pattern", "or_pattern"
      type = TreeSitter.field(pattern, "type")
      TreeSitter.each_named_child(pattern) do |child|
        each_binding(child, &block) unless child == type
      end
    end
  end
end
