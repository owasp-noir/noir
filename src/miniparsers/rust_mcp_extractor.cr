require "./entry_point_syntax"
require "./mcp_sdk_capability"
require "./rust_struct_fields"
require "./rust_use_imports"
require "./rust_cfg"
require "./rust_attribute"

module Noir::RustMcpExtractor
  extend self
  alias AST = Noir::EntryPointSyntax
  alias TS = Noir::TreeSitter
  alias Node = LibTreeSitter::TSNode
  alias Regions = Array(Tuple(Int32, Int32))

  # Each inline module has its own use declarations and request types. The
  # borrowed tree is live only during extract. Resource-only servers do not
  # need to collect struct fields at all.
  private class Scope
    getter imports : RustUseImports::Imports
    getter parent : Scope?
    @structs : Hash(String, RustStructFields::Shape)?

    def initialize(@root : Node, @source : String, @parent : Scope? = nil)
      @imports = RustUseImports.parse(@root, @source)
    end

    def structs
      @structs ||= RustStructFields.parse(@root, @source)
    end

    def inherited
      @parent if @imports.globs.includes?("super")
    end
  end

  def extract(source : String, test_regions : Regions? = nil) : Array(McpSdkCapability)
    capabilities = [] of McpSdkCapability
    first = source.byte_index("impl") || return capabilities
    regions = test_regions || RustCfg.test_regions(source)
    TS.parse_rust(source) do |root|
      each_impl(root, source, Scope.new(root, source), first, regions) do |node, scope|
        body = TS.field(node, "body") || next
        server = path(AST.field_text(node, "type", source)).partition('<')[0].rpartition("::")[2].strip.presence
        trait = path(AST.field_text(node, "trait", source))
        handler = sdk_name?(trait, "ServerHandler", scope)
        attributes = [] of Node
        TS.each_named_child(body) do |member|
          if inside_test_region?(member, regions)
            attributes.clear
            next
          end
          case TS.node_type(member)
          when "attribute_item"
            attributes << member
          when "line_comment", "block_comment"
            next
          when "function_item"
            method_capability(member, attributes, source, scope, server).try { |entry| capabilities << entry }
            if handler && AST.field_text(member, "name", source).in?("list_resources", "list_resource_templates")
              if block = TS.field(member, "body")
                resources(block, source, scope, server, capabilities)
              end
            end
            attributes.clear
          else
            attributes.clear
          end
        end
      end
    end
    capabilities.uniq!
  end

  # The next possible keyword advances monotonically in source order. Skip
  # subtrees ending before it, but let the AST decide what is actually an
  # impl (including local impls inside functions).
  private def each_impl(node : Node, source : String, scope : Scope, offset : Int32, regions : Regions,
                        &block : Node, Scope ->) : Int32
    TS.each_named_child(node) do |child|
      next if LibTreeSitter.ts_node_end_byte(child) <= offset
      start = LibTreeSitter.ts_node_start_byte(child).to_i
      if start > offset
        offset = source.byte_index("impl", start) || return source.bytesize
        next if LibTreeSitter.ts_node_end_byte(child) <= offset
      end
      next if inside_test_region?(child, regions)
      case TS.node_type(child)
      when "impl_item"
        block.call(child, scope)
      when "mod_item"
        if body = TS.field(child, "body")
          offset = each_impl(body, source, Scope.new(body, source, scope), offset, regions, &block)
        end
        next
      end
      offset = each_impl(child, source, scope, offset, regions, &block)
      break if offset >= LibTreeSitter.ts_node_end_byte(node)
    end
    offset
  end

  private def inside_test_region?(node : Node, regions : Regions) : Bool
    !regions.empty? && RustCfg.region_contains_byte?(LibTreeSitter.ts_node_start_byte(node).to_i, regions)
  end

  private def path(text : String) : String
    return text unless text.includes?(':') || text.includes?('#') || text.includes?('/')
    RustCodeView.byte_view(text, comments_only: true).gsub(/\s+|r#/, "")
  end

  private def method_capability(method : Node, attributes : Array(Node), source : String,
                                scope : Scope, server : String?) : McpSdkCapability?
    attributes.each do |item|
      attribute = TS.first_named_arg(item) || next
      identifier = TS.first_named_arg(attribute) || next
      marker = path(TS.node_text(identifier, source))
      kind = {"tool", "prompt"}.find { |candidate| sdk_name?(marker, candidate, scope) } || next
      explicit = TS.field(attribute, "arguments").try { |tree| registered_name(tree, source) }
      name, resolved = explicit || {AST.field_text(method, "name", source).lchop("r#"), true}
      fields = [] of String
      TS.field(method, "parameters").try do |params|
        TS.each_named_arg(params) do |param|
          type = TS.field(param, "type") || next
          next unless TS.node_type(type) == "generic_type"
          wrapper = path(AST.field_text(type, "type", source))
          next unless sdk_name?(wrapper, "Parameters", scope)
          args = TS.field(type, "type_arguments") || next
          next unless TS.named_arg_count(args) == 1
          arg = TS.first_named_arg(args) || next
          struct_fields(path(TS.node_text(arg, source)), scope, fields)
        end
      end
      return McpSdkCapability.new(kind, name, resolved, TS.node_start_row(item) + 1, fields.uniq!, server: server)
    end
    nil
  end

  # Preserve the expression for an unresolved name, including scoped paths
  # and macro calls. Commas in a nested token tree never end an assignment.
  private def registered_name(tree : Node, source : String) : Tuple(String, Bool)?
    position = 0
    matches = false
    start = finish = 0
    RustAttribute.each_token(tree) do |node, type|
      case type
      when "(", "[", "{", "line_comment", "block_comment"
        next
      when ",", ")", "]", "}"
        if matches && position >= 3
          literal = RustStringLiteral.read(source, start, finish)
          return {literal || source.byte_slice(start, finish - start), !literal.nil?}
        end
        position = 0
        next
      end
      case position
      when 0 then matches = type == "identifier" && TS.node_text(node, source).lchop("r#") == "name"
      when 1 then matches &&= type == "="
      when 2 then start = LibTreeSitter.ts_node_start_byte(node).to_i
      end
      finish = LibTreeSitter.ts_node_end_byte(node).to_i
      position += 1
    end
    nil
  end

  # Visit each shape once. A wide list of flattened siblings is not a
  # recursion depth, and a cycle must not grow the stack.
  private def struct_fields(name : String, scope : Scope, fields : Array(String))
    if (direct = scope.structs[name]?) && direct.flattened.empty?
      fields.concat(direct.fields)
      return
    end
    seen = Set(Tuple(Scope, String)).new
    pending = [{scope, name}]
    while pair = pending.pop?
      current, key = pair
      if key.starts_with?("crate::")
        while parent = current.parent
          current = parent
        end
        key = key.lchop("crate::")
      end
      while key.starts_with?("super::")
        current = current.parent || break
        key = key.lchop("super::")
      end
      key = key.lchop("self::")
      next if key.includes?("::") || !seen.add?({current, key})
      if shape = current.structs[key]?
        fields.concat(shape.fields)
        shape.flattened.reverse_each { |type| pending << {current, path(type)} }
      elsif current.imports.ambiguous.includes?(key)
        next
      elsif binding = current.imports.names[key]?
        pending << {current, binding} if binding.starts_with?("super::") || binding.starts_with?("crate::")
      elsif inherited = current.inherited
        pending << {inherited, key}
      end
    end
  end

  private def resources(node : Node, source : String, scope : Scope, server : String?,
                        result : Array(McpSdkCapability), line_offset : Int32 = 0, depth : Int32 = 0) : Nil
    skip = false
    TS.each_named_child(node) do |child|
      type = TS.node_type(child)
      case type
      when "attribute_item"
        skip ||= RustCfg.test_only_attribute?(TS.node_text(child, source))
        next
      when "line_comment", "block_comment"
        next
      end
      if skip
        skip = false
        next
      end
      case type
      when "function_item", "mod_item", "impl_item"
        next
      when "macro_invocation"
        next unless depth < 2 && AST.field_text(child, "macro", source).in?("vec", "std::vec", "alloc::vec")
        TS.each_named_arg(child) do |tree|
          next unless TS.node_type(tree) == "token_tree"
          text = TS.node_text(tree, source)
          next if text.bytesize < 2
          # Reparse the opaque vec! arguments as array elements, preserving lines.
          wrapped = "fn values() { let _ = [#{text.byte_slice(1, text.bytesize - 2)}]; }"
          TS.parse_rust(wrapped) do |root|
            function = TS.first_named_arg(root) || next
            body = TS.field(function, "body") || next
            resources(body, wrapped, scope, server, result, line_offset + TS.node_start_row(tree), depth + 1)
          end
        end
        next
      when "call_expression", "struct_expression"
        if entry = resource_entry(child, type, source, scope, server, line_offset)
          result << entry
          next
        end
      end
      resources(child, source, scope, server, result, line_offset, depth)
    end
  end

  private def resource_entry(child : Node, type : String, source : String, scope : Scope, server : String?,
                             line_offset : Int32) : McpSdkCapability?
    uri = name = nil
    case type
    when "call_expression"
      function = TS.field(child, "function")
      if function && TS.node_type(function) == "scoped_identifier"
        owner, _, method = path(TS.node_text(function, source)).rpartition("::")
        if method.in?("new", "builder") && {"Resource", "ResourceTemplate"}.any? { |kind| sdk_name?(owner, kind, scope) }
          args = AST.arguments(child)
          uri = args[0]?.try { |arg| resource_literal(arg, source) }
          name = args[1]?.try { |arg| resource_literal(arg, source) }
        end
      end
    when "struct_expression"
      owner = path(AST.field_text(child, "name", source))
      if {"RawResource", "RawResourceTemplate"}.any? { |kind| sdk_name?(owner, kind, scope) }
        body = TS.field(child, "body") || return
        TS.each_named_child(body) do |field|
          value = TS.field(field, "value") || next
          case AST.field_text(field, "field", source)
          when "uri", "uri_template" then uri = resource_literal(value, source)
          when "name"                then name = resource_literal(value, source)
          end
        end
      end
    end
    return unless uri
    McpSdkCapability.new("resource", name || uri, true, line_offset + TS.node_start_row(child) + 1, [] of String, uri, server)
  end

  private def resource_literal(node : Node, source : String) : String?
    16.times do
      case TS.node_type(node)
      when "string_literal", "raw_string_literal"
        return RustStringLiteral.from_node(node, source)
      when "parenthesized_expression"
        node = TS.first_named_arg(node) || return
      when "call_expression"
        function = TS.field(node, "function") || return
        return unless TS.node_type(function) == "field_expression"
        return unless AST.field_text(function, "field", source).in?("into", "to_owned", "to_string")
        args = TS.field(node, "arguments") || return
        return unless TS.named_arg_count(args) == 0
        node = TS.field(function, "value") || return
      else
        return
      end
    end
    nil
  end

  private def sdk_name?(name : String, expected : String, scope : Scope) : Bool
    return false if name.empty?
    absolute = name.starts_with?("::")
    first, separator, rest = name.lchop("::").partition("::")
    unless absolute
      loop do
        imports = scope.imports
        return false if imports.ambiguous.includes?(first) || imports.mods.includes?(first)
        if binding = imports.names[first]?
          qualified = separator.empty? ? binding : "#{binding}::#{rest}"
          if qualified.starts_with?("super::")
            scope = scope.parent || return false
            name = qualified.lchop("super::")
            first, separator, rest = name.partition("::")
            next
          end
          return qualified.starts_with?("rmcp::") && qualified.rpartition("::")[2].lchop("r#") == expected
        end
        if name == expected && imports.globs.any? { |glob| sdk_glob?(glob, expected) }
          return true
        end
        scope = scope.inherited || break
      end
    end
    first == "rmcp" && rest.rpartition("::")[2] == expected
  end

  private def sdk_glob?(glob : String, expected : String) : Bool
    case expected
    when "tool", "prompt" then glob == "rmcp"
    when "ServerHandler"  then glob.in?("rmcp", "rmcp::handler::server")
    when "Parameters"     then glob.in?("rmcp", "rmcp::handler::server::wrapper")
    else                       glob.in?("rmcp", "rmcp::model")
    end
  end
end
