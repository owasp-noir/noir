require "../ext/tree_sitter/tree_sitter"
require "../models/endpoint"

module Noir::TsTypeSchema
  alias Node = LibTreeSitter::TSNode
  MAX_SAFE_INTEGER = 9_007_199_254_740_991_i64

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

  def self.reference_name(node : Node, source : String) : String?
    parts = [] of String
    64.times do
      case Noir::TreeSitter.node_type(node)
      when "identifier", "type_identifier", "property_identifier"
        parts << Noir::TreeSitter.node_text(node, source)
        return parts.reverse!.join('.')
      when "nested_type_identifier", "nested_identifier", "member_expression"
        base = Noir::TreeSitter.field(node, "module") || Noir::TreeSitter.field(node, "object") || return
        member = Noir::TreeSitter.field(node, "name") || Noir::TreeSitter.field(node, "property") || return
        return unless Noir::TreeSitter.node_type(member).in?("identifier", "type_identifier", "property_identifier")
        parts << Noir::TreeSitter.node_text(member, source)
        node = base
      else
        return
      end
    end
    nil
  end

  def self.numeric_literal(raw : String) : (Int64 | Float64)?
    value = raw.delete('_')
    if integer = value.to_i64?
      return integer if -MAX_SAFE_INTEGER <= integer <= MAX_SAFE_INTEGER
      return integer.to_f64
    end
    sign = value.starts_with?('-') ? -1_i64 : 1_i64
    magnitude = value.lchop('-').lchop('+')
    prefix = magnitude.byte_slice(0, Math.min(2, magnitude.bytesize)).downcase
    base = {"0x" => 16, "0o" => 8, "0b" => 2}[prefix]?
    if base
      number = magnitude[2..].to_u64?(base) || return
      return number.to_f64 * sign if number > MAX_SAFE_INTEGER
      return number.to_i64 * sign
    end
    number = value.to_f64? || return
    number if number.finite?
  end

  private def self.merge(choices : Array(ParamSchema), nullable : Bool = false, depth : Int32 = 0) : ParamSchema?
    return if choices.empty? || depth > 32
    nullable ||= choices.any? { |choice| choice.nullable == true || choice.data_type == "null" }
    choices = choices.reject { |choice| choice.data_type == "null" }
    return ParamSchema.new("null", nullable: true) if choices.empty? && nullable
    return if choices.empty?
    kinds = choices.flat_map { |choice| choice.types || [choice.data_type] }.uniq!
    values = choices.all?(&.enum_values) ? choices.flat_map { |choice| choice.enum_values || [] of ParamSchema::Scalar }.uniq! : nil
    arrays = choices.select { |choice| choice.data_type == "array" }
    items = arrays.compact_map(&.items)
    item_schema = merge(items, items.any?(&.nullable.==(true)), depth + 1) if items.size == arrays.size
    ParamSchema.new(kinds.first, types: kinds.size > 1 ? kinds : nil, enum_values: values,
      nullable: nullable ? true : nil, items: item_schema)
  end

  private def self.read(node : Node, source : String, shadows : Set(String), depth : Int32,
                        &resolve : String -> ParamSchema?) : ParamSchema?
    return if depth > 32
    case Noir::TreeSitter.node_type(node)
    when "literal_type"
      value = Noir::TreeSitter.first_named_arg(node) || return
      case Noir::TreeSitter.node_type(value)
      when "string"
        ParamSchema.new("string", enum_values: [Noir::TreeSitter.decode_string_literal(value, source)] of ParamSchema::Scalar)
      when "number", "unary_expression"
        number = numeric_literal(Noir::TreeSitter.node_text(value, source)) || return
        ParamSchema.new(number.is_a?(Int64) ? "integer" : "number", enum_values: [number] of ParamSchema::Scalar)
      when "null"
        ParamSchema.new("null", nullable: true)
      when "true", "false"
        ParamSchema.new("boolean", enum_values: [Noir::TreeSitter.node_type(value) == "true"] of ParamSchema::Scalar)
      end
    when "predefined_type"
      kind = Noir::TreeSitter.node_text(node, source)
      ParamSchema.new(kind) if kind.in?("string", "number", "boolean", "object")
    when "type_identifier", "nested_type_identifier"
      reference_name(node, source).try { |name| resolve.call(name) }
    when "parenthesized_type", "readonly_type", "optional_type", "rest_type"
      Noir::TreeSitter.first_named_arg(node).try { |child| read(child, source, shadows, depth + 1, &resolve) }
    when "union_type"
      choices = [] of ParamSchema
      nullable = false
      Noir::TreeSitter.each_named_arg(node) do |part|
        next if Noir::TreeSitter.node_text(part, source) == "undefined"
        schema = read(part, source, shadows, depth + 1, &resolve) || return
        nullable ||= schema.nullable == true || schema.data_type == "null"
        choices << schema unless schema.data_type == "null"
      end
      return ParamSchema.new("null", nullable: true) if choices.empty? && nullable
      return if choices.empty?
      merge(choices, nullable)
    when "tuple_type"
      items = [] of ParamSchema
      complete = true
      Noir::TreeSitter.each_named_arg(node) do |part|
        rest = Noir::TreeSitter.node_type(part) == "rest_type"
        if Noir::TreeSitter.node_type(part).in?("required_parameter", "optional_parameter")
          name = Noir::TreeSitter.field(part, "name")
          rest = !!(name && Noir::TreeSitter.node_type(name) == "rest_pattern")
          type_node = Noir::TreeSitter.field(part, "type")
          part = type_node.try { |ann| Noir::TreeSitter.first_named_arg(ann) } || return
        end
        schema = read(part, source, shadows, depth + 1, &resolve)
        schema = schema.try(&.items) if rest
        if schema
          items << schema
        else
          complete = false
        end
      end
      ParamSchema.new("array", items: complete ? merge(items) : nil)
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
