require "../ext/tree_sitter/tree_sitter"
require "../utils/js_string_literal"

module Noir::JSStaticString
  # Tree nodes belong to the caller's parse block. Decode their byte view
  # immediately instead of retaining a node or copying its quoted source.
  def self.value(node : LibTreeSitter::TSNode, source : String) : String?
    node = Noir::TreeSitter.unwrap_expression(node)
    return unless Noir::TreeSitter.node_type(node).in?("string", "template_string")
    start = LibTreeSitter.ts_node_start_byte(node).to_i
    size = LibTreeSitter.ts_node_end_byte(node).to_i - start
    Noir::JSStringLiteral.decode(source.to_slice[start, size])
  end
end
