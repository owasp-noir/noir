require "../ext/tree_sitter/tree_sitter"
require "./rust_cfg"
require "./rust_string_literal"
require "./rust_attribute"

# What a Rust file's top-level items bring into scope, read from the tree:
#
#   use lemmy_api::{post::{create::create_post, save::save_post as save}};
#   pub use self::handlers::*;
#   #[path = "impl/real.rs"] mod real;
#
# gives `create_post => lemmy_api::post::create::create_post`,
# `save => lemmy_api::post::save::save_post`, the public glob
# `self::handlers`, the module `real` at `impl/real.rs`, and the file's own
# top-level fns and `&str` constants. Only the top level is read: a `use`
# inside a fn or an inline `mod` is scoped to that block. Items under `#[cfg(test)]` are left
# out, and a name two `use`s bind to different paths is dropped as
# ambiguous (e.g. `#[cfg(feature = "a")]` / `#[cfg(not(feature = "a"))]`).
#
# No file I/O: callers hand over source text.
module Noir::RustUseImports
  # Owned byte coordinates survive the Tree-sitter parse callback. A line
  # alone cannot distinguish two functions defined on the same line.
  record FunctionSpan, line : Int32, row : Int32, start : Int32, size : Int32

  class Imports
    # local name => full path as written
    getter names = {} of String => String
    getter globs = [] of String
    # The subset re-exported with `pub use`.
    getter pub_names = Set(String).new
    getter pub_globs = [] of String
    # Unambiguous top-level `fn` name => declaration span and 1-based name line.
    getter fns = {} of String => FunctionSpan
    # Include unit and tuple types, which have no named wire fields.
    getter declared_types = Set(String).new
    getter ambiguous_fns = Set(String).new
    # Declared `mod name;` / `mod name { }` names.
    getter mods = Set(String).new
    # `#[path = "…"] mod name;` => that path.
    getter mod_paths = {} of String => String
    getter ambiguous = Set(String).new
    # Top-level `const NAME: &str = "…";` / `static` (not `static mut`)
    # name => its literal text, or the path it aliases (`= OTHER;`). Any
    # other value (`concat!`, `format!`, a call) is not recorded.
    getter consts = {} of String => ConstValue
    # Top-level `const` / `static` name => start byte, nil when it is not unique.
    getter tables = {} of String => Int32?
  end

  record ConstValue, text : String, alias : Bool

  STR_TYPE_RE = /\A&(?:'static)?str\z/

  def self.parse(source : String) : Imports
    Noir::TreeSitter.parse_rust(source) do |root|
      return parse(root, source)
    end
    Imports.new
  end

  # Return only owned strings and line numbers; no borrowed nodes escape.
  def self.parse(root : LibTreeSitter::TSNode, source : String) : Imports
    imports = Imports.new
    conflicting_consts = Set(String).new
    crate_is_test_only = false
    type_aliases = nil.as(Hash(String, String)?)
    conflicting_aliases = nil.as(Set(String)?)
    test_only_alias = false
    Noir::TreeSitter.each_named_child(root) do |item|
      case Noir::TreeSitter.rust_node_type(item)
      when "inner_attribute_item"
        crate_is_test_only ||= RustCfg.test_only_attribute?(Noir::TreeSitter.node_text(item, source))
      when "attribute_item"
        test_only_alias ||= RustCfg.test_only_attribute?(Noir::TreeSitter.node_text(item, source))
        next
      when "line_comment", "block_comment"
        next
      when "type_item"
        if !test_only_alias && (name = Noir::TreeSitter.field(item, "name")) && (target = Noir::TreeSitter.field(item, "type"))
          key = Noir::TreeSitter.node_text(name, source).lchop("r#")
          # Generic aliases need substitution; never treat one as a concrete
          # string type merely because its uninstantiated body contains str.
          text = Noir::TreeSitter.field(item, "type_parameters") ? "" : code_text(target, source)
          aliases = type_aliases ||= {} of String => String
          unless conflicting_aliases.try(&.includes?(key))
            if (existing = aliases[key]?) && existing != text
              aliases.delete(key)
              (conflicting_aliases ||= Set(String).new) << key
            else
              aliases[key] = text
            end
          end
        end
      end
      test_only_alias = false
    end
    return imports if crate_is_test_only

    attrs = [] of LibTreeSitter::TSNode
    Noir::TreeSitter.each_named_child(root) do |item|
      type = Noir::TreeSitter.rust_node_type(item)
      if type == "attribute_item"
        attrs << item
        next
      end
      next if type == "line_comment" || type == "block_comment"
      item_attrs = attrs
      attrs = [] of LibTreeSitter::TSNode
      next if item_attrs.any? { |attr| RustCfg.test_only_attribute?(Noir::TreeSitter.node_text(attr, source)) }
      case type
      when "use_declaration"
        arg = Noir::TreeSitter.field(item, "argument") || next
        pub = Noir::TreeSitter.node_text(item, source).starts_with?("pub")
        collect(arg, "", pub, source, imports, 0)
      when "struct_item", "enum_item"
        if name = Noir::TreeSitter.field(item, "name")
          imports.declared_types << Noir::TreeSitter.node_text(name, source).lchop("r#")
        end
      when "function_item"
        if name = Noir::TreeSitter.field(item, "name")
          key = Noir::TreeSitter.node_text(name, source).lchop("r#")
          unless imports.ambiguous_fns.includes?(key)
            if imports.fns.has_key?(key)
              imports.fns.delete(key)
              imports.ambiguous_fns << key
            else
              start = LibTreeSitter.ts_node_start_byte(item).to_i
              imports.fns[key] = FunctionSpan.new(Noir::TreeSitter.node_start_row(name) + 1,
                Noir::TreeSitter.node_start_row(item), start, LibTreeSitter.ts_node_end_byte(item).to_i - start)
            end
          end
        end
      when "mod_item"
        name = Noir::TreeSitter.field(item, "name") || next
        mod_name = Noir::TreeSitter.node_text(name, source).lchop("r#")
        imports.mods << mod_name
        item_attrs.each do |attr|
          attribute = RustAttribute.read(attr, source) || next
          next unless attribute.name == "path"
          value = attribute.value || next
          RustStringLiteral.from_node(value, source).try { |path| imports.mod_paths[mod_name] = path }
        end
      when "const_item", "static_item"
        add_const(item, source, imports, conflicting_consts, type_aliases)
        if name = Noir::TreeSitter.field(item, "name")
          key = Noir::TreeSitter.node_text(name, source).lchop("r#")
          imports.tables[key] = imports.tables.has_key?(key) ? nil : LibTreeSitter.ts_node_start_byte(item).to_i
        end
      end
    end
    imports
  end

  # A name defined twice (cfg twins) with different or unreadable values is
  # left out.
  private def self.add_const(item : LibTreeSitter::TSNode, source : String, imports : Imports,
                             conflicting : Set(String), type_aliases : Hash(String, String)?)
    name = Noir::TreeSitter.field(item, "name") || return
    key = Noir::TreeSitter.node_text(name, source).lchop("r#")
    return if conflicting.includes?(key)
    entry = const_value(item, source, type_aliases)
    if entry.nil? || ((existing = imports.consts[key]?) && existing != entry)
      imports.consts.delete(key)
      conflicting << key
      return
    end
    imports.consts[key] = entry
  end

  private def self.const_value(item : LibTreeSitter::TSNode, source : String, type_aliases : Hash(String, String)?) : ConstValue?
    type = Noir::TreeSitter.field(item, "type") || return
    value = Noir::TreeSitter.field(item, "value") || return
    mutable = false
    Noir::TreeSitter.each_named_child(item) { |child| mutable ||= Noir::TreeSitter.rust_node_type(child) == "mutable_specifier" }
    return if mutable || !string_type?(code_text(type, source), type_aliases)
    16.times do
      break unless Noir::TreeSitter.rust_node_type(value) == "parenthesized_expression"
      value = Noir::TreeSitter.first_named_arg(value) || return
    end
    case Noir::TreeSitter.rust_node_type(value)
    when "string_literal", "raw_string_literal"
      RustStringLiteral.from_node(value, source).try { |text| ConstValue.new(text, false) }
    when "identifier", "scoped_identifier"
      ConstValue.new(code_text(value, source), true)
    end
  end

  private def self.string_type?(text : String, aliases : Hash(String, String)?) : Bool
    16.times do
      return true if text.matches?(STR_TYPE_RE)
      return false unless aliases
      text = aliases[text.lchop("self::").lchop("r#")]? || return false
    end
    false
  end

  private def self.collect(node : LibTreeSitter::TSNode, prefix : String, pub : Bool,
                           source : String, imports : Imports, depth : Int32)
    return if depth > 16
    case Noir::TreeSitter.rust_node_type(node)
    when "use_as_clause"
      path = Noir::TreeSitter.field(node, "path") || return
      alias_node = Noir::TreeSitter.field(node, "alias") || return
      local = Noir::TreeSitter.node_text(alias_node, source)
      add(imports, local, self_path(join(prefix, code_text(path, source))), pub) unless local == "_"
    when "scoped_use_list"
      inner = Noir::TreeSitter.field(node, "path").try { |p| join(prefix, code_text(p, source)) } || prefix
      list = Noir::TreeSitter.field(node, "list") || return
      collect(list, inner, pub, source, imports, depth + 1)
    when "use_list"
      Noir::TreeSitter.each_named_child(node) { |child| collect(child, prefix, pub, source, imports, depth + 1) }
    when "use_wildcard"
      path = join(prefix, code_text(node, source).rchop("*").rchop("::"))
      imports.globs << path
      imports.pub_globs << path if pub
    when "identifier", "scoped_identifier", "self", "crate", "super"
      full = self_path(join(prefix, code_text(node, source)))
      add(imports, full.split("::").last, full, pub)
    end
  end

  private def self.code_text(node : LibTreeSitter::TSNode, source : String) : String
    RustCodeView.byte_view(Noir::TreeSitter.node_text(node, source), comments_only: true).gsub(/\s+/, "")
  end

  # `a::b::self` (from `use a::b::{self}`) names `a::b`.
  private def self.self_path(path : String) : String
    path.ends_with?("::self") ? path.rchop("::self") : path
  end

  private def self.add(imports : Imports, local : String, full : String, pub : Bool)
    local = local.lchop("r#")
    return if imports.ambiguous.includes?(local)
    if (existing = imports.names[local]?) && existing != full
      imports.names.delete(local)
      imports.pub_names.delete(local)
      imports.ambiguous << local
      return
    end
    imports.names[local] = full
    imports.pub_names << local if pub
  end

  private def self.join(prefix : String, path : String) : String
    path = path.lchop("::")
    return path if prefix.empty?
    return prefix if path.empty?
    "#{prefix}::#{path}"
  end
end
