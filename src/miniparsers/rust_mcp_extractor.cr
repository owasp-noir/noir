require "./entry_point_syntax"
require "./mcp_sdk_capability"
require "./rust_struct_fields"
require "./rust_use_imports"

module Noir::RustMcpExtractor
  extend self
  alias AST = Noir::EntryPointSyntax
  alias TS = Noir::TreeSitter
  alias Node = LibTreeSitter::TSNode

  def extract(source : String,
              test_regions : Array(Tuple(Int32, Int32)) = [] of Tuple(Int32, Int32)) : Array(McpSdkCapability)
    capabilities = [] of McpSdkCapability
    imports = RustUseImports.parse(source)
    return capabilities unless imports.names.values.any?(&.starts_with?("rmcp::")) ||
                               imports.globs.any?(&.starts_with?("rmcp")) || source.includes?("#[rmcp::")
    structs = RustStructFields.parse(source)
    TS.parse_rust(source) do |root|
      TS.walk(root) do |node|
        next unless TS.node_type(node) == "impl_item" && (body = TS.field(node, "body"))
        server = AST.field_text(node, "type", source).split('<', 2)[0].split("::").last.presence
        trait = AST.field_text(node, "trait", source)
        attributes = [] of Node
        TS.each_named_child(body) do |member|
          if inside_test_region?(member, test_regions)
            attributes.clear
            next
          end

          case TS.node_type(member)
          when "attribute_item"
            attributes << member
          when "line_comment", "block_comment"
            next
          when "function_item"
            method_capability(member, attributes, source, imports, structs, server).try { |entry| capabilities << entry }
            method = AST.field_text(member, "name", source)
            if sdk_name?(trait, "ServerHandler", imports) && method.in?("list_resources", "list_resource_templates")
              capabilities.concat(resources(member, source, imports, server))
            end
            attributes.clear
          else
            attributes.clear
          end
        end
      end
    end
    capabilities.uniq
  end

  private def inside_test_region?(node : Node, regions : Array(Tuple(Int32, Int32))) : Bool
    return false if regions.empty?
    start_byte = LibTreeSitter.ts_node_start_byte(node).to_i
    regions.any? { |start, finish| start_byte >= start && start_byte < finish }
  end

  private def method_capability(method : Node, attributes : Array(Node), source : String,
                                imports : RustUseImports::Imports, structs : Hash(String, RustStructFields::Shape),
                                server : String?) : McpSdkCapability?
    attributes.each do |attribute|
      text = TS.node_text(attribute, source)
      marker = text.match(/\A#\[\s*([\w:]+)/).try(&.[1]) || next
      kind = {"tool", "prompt"}.find { |candidate| sdk_name?(marker, candidate, imports) } || next
      explicit = text.match(/(?:\(|,)\s*name\s*=\s*("(?:[^"\\]|\\.)*"|[\w:]+)/).try(&.[1])
      literal = explicit.try { |name| AST.quoted(name) }
      method_name = AST.field_text(method, "name", source).lchop("r#")
      fields = [] of String
      TS.field(method, "parameters").try do |params|
        TS.each_named_arg(params) do |param|
          type = AST.field_text(param, "type", source)
          generic = type.match(/\A([\w:]+)\s*<\s*(?:[\w:]+::)?(\w+)\s*>\z/) || next
          next unless sdk_name?(generic[1], "Parameters", imports)
          fields.concat(struct_fields(generic[2], structs, Set(String).new))
        end
      end
      return McpSdkCapability.new(kind, literal || explicit || method_name, explicit.nil? || !literal.nil?,
        TS.node_start_row(attribute) + 1, fields.uniq!, server: server)
    end
    nil
  end

  private def struct_fields(name : String, structs : Hash(String, RustStructFields::Shape), seen : Set(String)) : Array(String)
    fields = [] of String
    return fields unless seen.size < 8 && seen.add?(name) && (shape = structs[name]?)
    fields.concat(shape.fields)
    shape.flattened.each { |type| fields.concat(struct_fields(type.split("::").last, structs, seen)) }
    fields
  end

  private def resources(method : Node, source : String, imports : RustUseImports::Imports, server : String?,
                        line_offset : Int32 = 0, depth : Int32 = 0) : Array(McpSdkCapability)
    result = [] of McpSdkCapability
    TS.walk(method) do |node|
      uri = name = nil
      case TS.node_type(node)
      when "macro_invocation"
        next unless depth < 2 && AST.field_text(node, "macro", source) == "vec"
        tree = nil
        TS.each_named_arg(node) { |arg| tree = arg if TS.node_type(arg) == "token_tree" }
        next unless tree
        text = TS.node_text(tree, source)
        next unless text.size >= 2
        # Tree-sitter keeps a macro's arguments as tokens rather than Rust expressions.
        # Parse the elements of this standard list macro as array expressions.
        wrapped = "fn values() { let _ = [#{text[1...-1]}]; }"
        TS.parse_rust(wrapped) do |root|
          result.concat(resources(root, wrapped, imports, server, line_offset + TS.node_start_row(tree), depth + 1))
        end
        next
      when "call_expression"
        function = AST.field_text(node, "function", source)
        owner, _, method_name = function.rpartition("::")
        next unless method_name.in?("new", "builder") && {"Resource", "ResourceTemplate"}.any? { |kind| sdk_name?(owner, kind, imports) }
        args = AST.arguments(node)
        uri = args[0]?.try { |value| TS.node_text(value, source) }.try { |value| AST.quoted(value) }
        name = args[1]?.try { |value| TS.node_text(value, source) }.try { |value| AST.quoted(value) }
      when "struct_expression"
        type = AST.field_text(node, "name", source)
        next unless {"RawResource", "RawResourceTemplate"}.any? { |kind| sdk_name?(type, kind, imports) }
        body = TS.field(node, "body") || next
        TS.each_named_child(body) do |field|
          value = resource_literal(AST.field_text(field, "value", source))
          case AST.field_text(field, "field", source)
          when "uri", "uri_template" then uri = value
          when "name"                then name = value
          end
        end
      end
      next unless uri
      result << McpSdkCapability.new("resource", name || uri, true, line_offset + TS.node_start_row(node) + 1, [] of String, uri, server)
    end
    result
  end

  private def resource_literal(value : String) : String?
    AST.quoted(value.sub(/\s*\.(?:to_string|to_owned|into)\(\)\z/, ""))
  end

  private def sdk_name?(name : String, expected : String, imports : RustUseImports::Imports) : Bool
    qualified = imports.names[name]? || name
    (qualified.starts_with?("rmcp::") && qualified.split("::").last == expected) ||
      (name == expected && imports.globs.any? { |path| path == "rmcp" || path.starts_with?("rmcp::") })
  end
end
