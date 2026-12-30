require "../utils/char_offsets"
require "../ext/tree_sitter/tree_sitter"

# Same-class method references in functional Spring routes. An identically
# named method on another router or a bean cannot supply a this::handler.
module Noir::JavaRouterHandlers
  extend self

  private alias TS = Noir::TreeSitter
  private alias Node = LibTreeSitter::TSNode
  private alias Key = Tuple(UInt32, String)
  record Definition, owner : String, name : String, line : Int32, offset : UInt32

  # Index by the registration call's character offset, as used by the router scanner.
  def bindings(root : Node, offsets : Noir::CharOffsets) : Hash(Int32, Definition)
    source = offsets.content
    definitions = Hash(Key, Definition?).new
    references = Hash(Int32, Key).new
    TS.walk(root) do |node|
      case TS.java_node_type(node)
      when "method_declaration"
        params = TS.field(node, "parameters") || next
        next unless TS.named_arg_count(params) == 1 && TS.field(node, "body")
        param = TS.first_named_arg(params) || next
        type = TS.field(param, "type") || next
        next unless TS.node_text(type, source).rpartition('.').last == "ServerRequest"
        body = TS.parent(node) || next
        owner = TS.parent(body).try { |decl| TS.field(decl, "name") } || next
        name = TS.field(node, "name") || next
        method = TS.node_text(name, source)
        key = {LibTreeSitter.ts_node_start_byte(body), method}
        definitions[key] = definitions.has_key?(key) ? nil : Definition.new(TS.node_text(owner, source), method, TS.node_start_row(name) + 1, LibTreeSitter.ts_node_start_byte(name))
      when "method_reference"
        ref = TS.node_text(node, source).match(/\A(?:this|new\s+([\w$]+)\s*\(\s*\))\s*::\s*([\w$]+)\z/) || next
        args = TS.parent(node) || next
        next unless TS.java_node_type(args) == "argument_list"
        call = TS.parent(args) || next
        name = TS.field(call, "name") || next
        offset = offsets.char(LibTreeSitter.ts_node_start_byte(name).to_i)
        while parent = TS.parent(call)
          if TS.java_node_type(parent).in?("class_body", "interface_body", "enum_body")
            if constructed = ref[1]?
              owner = TS.parent(parent).try { |decl| TS.field(decl, "name") }
              break unless owner && TS.node_text(owner, source) == constructed
            end
            references[offset] = {LibTreeSitter.ts_node_start_byte(parent), ref[2]}
            break
          end
          call = parent
        end
      end
    end
    result = Hash(Int32, Definition).new
    references.each { |offset, key| definitions[key]?.try { |definition| result[offset] = definition } }
    result
  end
end
