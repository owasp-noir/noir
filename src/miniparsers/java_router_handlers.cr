require "../ext/tree_sitter/tree_sitter"

# Same-class method references in functional Spring routes. An identically
# named method on another router or a bean cannot supply a this::handler.
module Noir::JavaRouterHandlers
  extend self

  private alias TS = Noir::TreeSitter
  private alias Node = LibTreeSitter::TSNode
  private alias Key = Tuple(UInt32, String)
  record Definition, owner : String, name : String, line : Int32, offset : UInt32

  # Index by the verb's character offset, as used by the router scanner.
  def bindings(root : Node, source : String) : Hash(Int32, Definition)
    definitions = Hash(Key, Definition?).new
    references = Hash(Int32, Key).new
    TS.walk(root) do |node|
      case TS.node_type(node)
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
        ref = TS.node_text(node, source).match(/\Athis\s*::\s*([\w$]+)\z/) || next
        args = TS.parent(node) || next
        next unless TS.node_type(args) == "argument_list"
        call = TS.parent(args) || next
        name = TS.field(call, "name") || next
        # route(GET("/items"), this::list) puts the verb in the predicate.
        if TS.node_text(name, source).in?("route", "andRoute")
          predicate = TS.first_named_arg(args) || next
          name = TS.field(predicate, "name") || next
        end
        offset = source.byte_index_to_char_index(LibTreeSitter.ts_node_start_byte(name).to_i) || next
        while parent = TS.parent(call)
          if TS.node_type(parent).in?("class_body", "interface_body", "enum_body")
            references[offset] = {LibTreeSitter.ts_node_start_byte(parent), ref[1]}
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
