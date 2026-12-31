require "../ext/tree_sitter/tree_sitter"
require "./rust_cfg"
require "./rust_attribute"

# Wire names of a Rust source's named-field structs, the way serde and
# Rocket's `FromForm` read them (deserr's `#[deserr(rename_all = camelCase)]`
# is read like serde's): a container `#[serde(rename_all = "…")]`
# recases every field, a field's `#[serde(rename = "…")]` or Rocket
# `#[field(name = "…")]` replaces its name, and `skip` / `skip_deserializing`
# fields are left out. Serde aliases are additional input names. Transparent
# structs and from/try_from conversions use their input type's fields.
# A `flatten` field's own name is never on the wire:
# its type's fields are, so its type text is kept in `Shape#flattened` for
# the caller to resolve. Tuple and unit structs without an input conversion
# have no named fields and are omitted, and so are structs of inline `mod`s:
# a bare name in a file means
# its top-level item, never `mod legacy { struct X }`.
#
# No file I/O: callers hand over source text.
module Noir::RustStructFields
  record Shape, fields : Array(String), flattened : Array(String)

  alias Node = LibTreeSitter::TSNode
  record Options, name : String?, rename_all : String?, omitted : Bool, flattened : Bool,
    aliases : Array(String)?, transparent : Bool, input_type : String?

  # Conflicting cfg definitions must not supply another variant's fields.
  def self.parse(source : String) : Hash(String, Shape)
    Noir::TreeSitter.parse_rust(source) do |root|
      return parse(root, source)
    end
    {} of String => Shape
  end

  # Reuse a caller-owned tree when collecting several kinds of metadata.
  def self.parse(root : Node, source : String) : Hash(String, Shape)
    structs = {} of String => Shape
    Noir::TreeSitter.each_named_child(root) do |item|
      next unless Noir::TreeSitter.node_type(item) == "inner_attribute_item"
      return structs if RustCfg.test_only_attribute?(Noir::TreeSitter.node_text(item, source))
    end
    collect(root, source, structs)
    structs
  end

  private def self.collect(container : LibTreeSitter::TSNode, source : String,
                           structs : Hash(String, Shape))
    attrs = [] of Node
    conflicting = Set(String).new
    Noir::TreeSitter.each_named_child(container) do |child|
      case Noir::TreeSitter.node_type(child)
      when "attribute_item"
        attrs << child
      when "line_comment", "block_comment"
        next
      when "struct_item"
        test_only = attrs.any? { |attr| RustCfg.test_only_attribute?(Noir::TreeSitter.node_text(attr, source)) }
        if !test_only && (name = Noir::TreeSitter.field(child, "name"))
          key = Noir::TreeSitter.node_text(name, source).lchop("r#")
          unless conflicting.includes?(key)
            shape = fields_of(child, attrs, source)
            if shape.nil? || ((previous = structs[key]?) && !same_wire_fields?(previous, shape))
              structs.delete(key)
              conflicting << key
            else
              structs[key] ||= shape
            end
          end
        end
        attrs.clear
      else
        attrs.clear
      end
    end
  end

  private def self.same_wire_fields?(left : Shape, right : Shape) : Bool
    left == right || (left.flattened == right.flattened && left.fields.sort == right.fields.sort)
  end

  private def self.fields_of(struct_node : LibTreeSitter::TSNode, container_attrs : Array(Node),
                             source : String) : Shape?
    container = options(container_attrs, source)
    # Serde deserializes the conversion type, then constructs this type.
    # The implementation fields are never request keys in that representation.
    if input_type = container.input_type
      return Shape.new([] of String, [input_type])
    end
    body = Noir::TreeSitter.field(struct_node, "body")
    return unless body && Noir::TreeSitter.node_type(body) == "field_declaration_list"
    rename_all = container.rename_all

    fields = [] of String
    flattened = [] of String
    transparent_types = nil.as(Array(String)?)
    has_aliases = false
    attrs = [] of Node
    Noir::TreeSitter.each_named_child(body) do |child|
      case Noir::TreeSitter.node_type(child)
      when "attribute_item"
        attrs << child
      when "field_declaration"
        field_options = options(attrs, source)
        if attrs.any? { |attr| RustCfg.test_only_attribute?(Noir::TreeSitter.node_text(attr, source)) }
          # The field does not exist in production builds.
        elsif container.transparent
          if !field_options.omitted && (type = Noir::TreeSitter.field(child, "type"))
            (transparent_types ||= [] of String) << Noir::TreeSitter.node_text(type, source)
          end
        elsif field_options.flattened
          if !field_options.omitted && (type = Noir::TreeSitter.field(child, "type"))
            flattened << Noir::TreeSitter.node_text(type, source)
          end
        elsif (name_node = Noir::TreeSitter.field(child, "name")) && !field_options.omitted
          fields << (field_options.name || recase(Noir::TreeSitter.node_text(name_node, source).lchop("r#"), rename_all))
          if aliases = field_options.aliases
            fields.concat(aliases)
            has_aliases = true
          end
        end
        attrs.clear
      end
    end
    if container.transparent
      return unless transparent_types && transparent_types.size == 1
      return Shape.new([] of String, transparent_types)
    end
    fields.uniq! if has_aliases
    Shape.new(fields, flattened)
  end

  private def self.options(attrs : Array(Node), source : String) : Options
    name = rename_all = nil
    omitted = flattened = false
    aliases = nil.as(Array(String)?)
    transparent = false
    input_type = nil
    attrs.each do |attr|
      attribute = RustAttribute.read(attr, source) || next
      tree = attribute.arguments || next
      if attribute.name.in?("serde", "deserr")
        RustAttribute.each_option(tree, source) do |option|
          case option.name
          when "skip", "skip_deserializing" then omitted ||= option.flag?
          when "flatten"                    then flattened ||= option.flag?
          when "rename"                     then name ||= deserialize_name(option, source)
          when "alias"
            if attribute.name == "serde" && (value = RustAttribute.string_value(option, source))
              (aliases ||= [] of String) << value
            end
          when "transparent"
            transparent ||= attribute.name == "serde" && option.flag?
          when "from", "try_from"
            input_type ||= RustAttribute.string_value(option, source) if attribute.name == "serde"
          when "rename_all"
            rename_all ||= deserialize_name(option, source)
            # deserr also accepts bare case-rule identifiers.
            if rename_all.nil? && attribute.name == "deserr" && option.assigned && option.arguments.nil? && (value = option.value)
              rename_all = Noir::TreeSitter.node_text(value, source) if Noir::TreeSitter.node_type(value) == "identifier"
            end
          end
        end
      elsif attribute.name == "field"
        RustAttribute.each_option(tree, source) do |option|
          next unless option.name == "name"
          name ||= RustAttribute.string_value(option, source) || uncased_name(option, source)
        end
      end
    end
    Options.new(name, rename_all, omitted, flattened, aliases, transparent, input_type)
  end

  private def self.deserialize_name(option : RustAttribute::Option, source : String) : String?
    return RustAttribute.string_value(option, source) if option.assigned
    tree = option.arguments || return
    RustAttribute.each_option(tree, source) do |nested|
      return RustAttribute.string_value(nested, source) if nested.name == "deserialize"
    end
    nil
  end

  private def self.uncased_name(option : RustAttribute::Option, source : String) : String?
    return unless option.assigned && (value = option.value) && (tree = option.arguments)
    return unless Noir::TreeSitter.node_type(value) == "identifier" && Noir::TreeSitter.node_text(value, source) == "uncased"
    literal = nil
    Noir::TreeSitter.each_named_arg(tree) do |child|
      return if literal
      literal = child
    end
    literal.try { |node| RustStringLiteral.from_node(node, source) }
  end

  # Serde's field rules preserve existing capitals and use ASCII casing:
  # serde-rs/serde, v1.0.228, serde_derive/src/internals/case.rs.
  def self.recase(name : String, rule : String?) : String
    case rule
    when "UPPERCASE", "SCREAMING_SNAKE_CASE" then name.upcase(:ascii)
    when "kebab-case"                        then name.tr("_", "-")
    when "SCREAMING-KEBAB-CASE"              then name.upcase(:ascii).tr("_", "-")
    when "PascalCase", "camelCase"
      String.build(name.bytesize) do |output|
        capitalize = true
        first = true
        name.each_char do |char|
          if char == '_'
            capitalize = true
          else
            char = char.upcase(:ascii) if capitalize
            char = char.downcase(:ascii) if first && rule == "camelCase"
            output << char
            capitalize = first = false
          end
        end
      end
    else
      name
    end
  end
end
