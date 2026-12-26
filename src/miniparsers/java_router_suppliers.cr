require "../ext/tree_sitter/tree_sitter"

module Noir::JavaRouterSuppliers
  extend self

  private alias TS = Noir::TreeSitter
  private alias Node = LibTreeSitter::TSNode
  alias Span = Range(Int32, Int32)

  # Link nest(path(...), routes()) to the body of a no-argument
  # Supplier<RouterFunction<...>> method on this class. Use character
  # offsets, like the Spring builder scanner, even after non-ASCII text.
  def bindings(root : Node, source : String) : Hash(Int32, Span)
    result = Hash(Int32, Span).new
    return result unless source.includes?("Supplier") && source.includes?("RouterFunction")
    definitions = Hash(Tuple(Int32, String), Span?).new
    calls = Hash(Int32, Tuple(Int32, String)).new
    TS.walk(root) do |node|
      case TS.node_type(node)
      when "method_declaration"
        type = TS.field(node, "type") || next
        next unless TS.node_text(type, source).matches?(/\bSupplier\s*<\s*(?:[\w$]+\.)*RouterFunction\b/)
        params = TS.field(node, "parameters") || next
        next unless TS.named_arg_count(params).zero?
        body = TS.field(node, "body") || next
        key = method_key(node, source) || next
        start = source.byte_index_to_char_index(LibTreeSitter.ts_node_start_byte(body).to_i) || next
        stop = source.byte_index_to_char_index(LibTreeSitter.ts_node_end_byte(body).to_i) || next
        definitions[key] = definitions.has_key?(key) ? nil : (start...stop)
      when "method_invocation"
        name = TS.field(node, "name") || next
        next unless TS.node_text(name, source).in?("nest", "andNest")
        args = TS.field(node, "arguments") || next
        next unless TS.named_arg_count(args) == 2
        supplier = nil
        TS.each_named_arg(args) { |arg| supplier = arg }
        call = supplier || next
        next unless TS.node_type(call) == "method_invocation"
        receiver = TS.field(call, "object")
        next if receiver && TS.node_type(receiver) != "this"
        actual = TS.field(call, "arguments") || next
        next unless TS.named_arg_count(actual).zero?
        offset = source.byte_index_to_char_index(LibTreeSitter.ts_node_start_byte(args).to_i) || next
        calls[offset] = method_key(call, source) || next
      end
    end
    calls.each do |offset, key|
      definitions[key]?.try { |span| result[offset] = span }
    end
    result
  end

  private def method_key(node : Node, source : String) : Tuple(Int32, String)?
    name = TS.field(node, "name") || return
    while parent = TS.parent(node)
      if TS.node_type(parent).in?("class_body", "interface_body", "enum_body")
        return {LibTreeSitter.ts_node_start_byte(parent).to_i, TS.node_text(name, source)}
      end
      node = parent
    end
    nil
  end
end
