require "../ext/tree_sitter/tree_sitter"
require "../models/endpoint"

module Noir::TsTypeSchema
  alias Node = LibTreeSitter::TSNode

  # Parse annotations as syntax. Resolution of names belongs to the caller's
  # module; AST nodes never escape the tree's lifetime.
  def self.parse(type : String, shadows : Set(String), &resolve : String -> ParamSchema?) : ParamSchema?
    source = "type Value = #{type}"
    schema = nil.as(ParamSchema?)
    Noir::TreeSitter.parse(source, LibTreeSitter.tree_sitter_typescript) do |root|
      declaration = Noir::TreeSitter.first_named_arg(root)
      value = declaration.try { |node| Noir::TreeSitter.field(node, "value") }
      schema = read(value, source, shadows, 0, &resolve) if value
    end
    schema
  end

  private def self.read(node : Node, source : String, shadows : Set(String), depth : Int32,
                        &resolve : String -> ParamSchema?) : ParamSchema?
    return if depth > 32
    case Noir::TreeSitter.node_type(node)
    when "predefined_type"
      kind = Noir::TreeSitter.node_text(node, source)
      ParamSchema.new(kind) if kind.in?("string", "number", "boolean", "object")
    when "type_identifier", "nested_type_identifier"
      resolve.call(Noir::TreeSitter.node_text(node, source))
    when "parenthesized_type", "readonly_type"
      Noir::TreeSitter.first_named_arg(node).try { |child| read(child, source, shadows, depth + 1, &resolve) }
    when "array_type"
      item = Noir::TreeSitter.first_named_arg(node) || return
      ParamSchema.new("array", items: read(item, source, shadows, depth + 1, &resolve))
    when "generic_type"
      name = Noir::TreeSitter.field(node, "name").try { |child| Noir::TreeSitter.node_text(child, source) } || return
      return unless name.in?("Array", "ReadonlyArray")
      return if shadows.includes?(name)
      args = Noir::TreeSitter.field(node, "type_arguments") || return
      item = Noir::TreeSitter.first_named_arg(args) || return
      ParamSchema.new("array", items: read(item, source, shadows, depth + 1, &resolve))
    end
  end
end
