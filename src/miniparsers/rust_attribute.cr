require "../ext/tree_sitter/tree_sitter"
require "./rust_string_literal"

# Read direct meta options from an attribute's token tree. Strings, comments
# and nested token trees stay opaque, so a quoted word cannot become a flag.
# Nodes returned here borrow the caller's tree and must not outlive parse_rust.
module Noir::RustAttribute
  alias Node = LibTreeSitter::TSNode
  record Attribute, name : String, arguments : Node?, value : Node?
  record Option, name : String, value : Node?, arguments : Node?, assigned : Bool do
    def flag? : Bool
      !assigned && value.nil? && arguments.nil?
    end
  end

  def self.read(item : Node, source : String) : Attribute?
    attribute = TreeSitter.first_named_arg(item) || return
    name = TreeSitter.first_named_arg(attribute) || return
    return unless TreeSitter.node_type(name) == "identifier"
    Attribute.new(TreeSitter.node_text(name, source).lchop("r#"),
      TreeSitter.field(attribute, "arguments"), TreeSitter.field(attribute, "value"))
  end

  # Include anonymous punctuation, but leave nested arguments opaque.
  def self.each_token(tree : Node, & : Node, String ->)
    cursor = LibTreeSitter.ts_tree_cursor_new(tree)
    begin
      return unless LibTreeSitter.ts_tree_cursor_goto_first_child(pointerof(cursor))
      loop do
        node = LibTreeSitter.ts_tree_cursor_current_node(pointerof(cursor))
        type = TreeSitter.node_type(node)
        yield node, type
        break unless LibTreeSitter.ts_tree_cursor_goto_next_sibling(pointerof(cursor))
      end
    ensure
      LibTreeSitter.ts_tree_cursor_delete(pointerof(cursor))
    end
  end

  def self.each_option(tree : Node, source : String, & : Option ->)
    name = nil
    value = arguments = nil
    assigned = false
    valid = true
    each_token(tree) do |node, type|
      case type
      when "(", "[", "{", "line_comment", "block_comment"
        # The opening delimiter and comments are not meta options.
      when ",", ")", "]", "}"
        yield Option.new(name, value, arguments, assigned) if name && valid && (!assigned || value)
        name = nil
        value = arguments = nil
        assigned = false
        valid = true
      when "="
        valid &&= !name.nil? && !assigned && value.nil? && arguments.nil?
        assigned = true
      else
        if name.nil? && type == "identifier"
          name = TreeSitter.node_text(node, source).lchop("r#")
        elsif type == "token_tree" && arguments.nil?
          arguments = node
        elsif assigned && value.nil? && arguments.nil?
          value = node
        else
          valid = false
        end
      end
    end
  end

  def self.string_value(option : Option, source : String) : String?
    return unless option.assigned && option.arguments.nil? && (value = option.value)
    return unless TreeSitter.node_type(value).in?("string_literal", "raw_string_literal")
    RustStringLiteral.from_node(value, source)
  end

  # Split direct arguments at punctuation nodes. Raw strings and nested
  # token trees are single nodes even when their text contains quotes or
  # commas. Preserve token boundaries when removing comments.
  def self.argument_texts(tree : Node, source : String) : Array(String)
    arguments = [] of String
    start = nil.as(Int32?)
    finish = 0
    angles = 0
    each_token(tree) do |node, type|
      case type
      when "(", "[", "{", "line_comment", "block_comment"
        next
      when ",", ")", "]", "}"
        if type == "," && angles > 0
          finish = LibTreeSitter.ts_node_end_byte(node).to_i
          next
        end
        if first = start
          text = source.byte_slice(first, finish - first)
          arguments << RustCodeView.byte_view(text, comments_only: true).strip
        end
        start = nil
      else
        angles += 1 if type == "<"
        angles = {0, angles - (type == ">>" ? 2 : 1)}.max if type.in?(">", ">>")
        start ||= LibTreeSitter.ts_node_start_byte(node).to_i
        finish = LibTreeSitter.ts_node_end_byte(node).to_i
      end
    end
    arguments
  end
end
