require "./entry_point_syntax"
require "./mcp_sdk_capability"
require "./kotlin_source_mask"

module Noir::KotlinMcpExtractor
  extend self
  alias AST = Noir::EntryPointSyntax
  alias TS = Noir::TreeSitter
  alias Node = LibTreeSitter::TSNode

  SDK   = "io.modelcontextprotocol.kotlin.sdk"
  KINDS = {"addTool" => "tool", "addPrompt" => "prompt", "addResource" => "resource", "addResourceTemplate" => "resource"}

  # Skip non-MCP Kotlin files before building a tree-sitter tree. The SDK
  # package must be imported in executable source; examples and comments are
  # not evidence that this file registers capabilities.
  def potential_source?(source : String) : Bool
    marker = "import #{SDK}."
    source.includes?(marker) && Noir::KotlinSourceMask.visible(source).includes?(marker)
  end

  def extract(source : String) : Array(McpSdkCapability)
    entries = [] of McpSdkCapability
    TS.parse_kotlin(source) do |root|
      imports = [] of String
      TS.walk(root) do |node|
        imports << TS.node_text(node, source) if TS.node_type(node) == "import_header"
      end
      next unless imports.any?(&.starts_with?("import #{SDK}."))
      server_types = imports.compact_map do |item|
        item.match(/\Aimport\s+io\.modelcontextprotocol\.kotlin\.sdk\.server\.Server(?:\s+as\s+(\w+))?\s*\z/).try { |match| match[1]? || "Server" }
      end
      server_types << "Server" if imports.includes?("import #{SDK}.server.*")
      next if server_types.empty?
      receivers = server_receivers(root, source, server_types)
      names = [] of String
      TS.walk(root) do |node|
        if parsed = call(node, source)
          name, owner, args = parsed
          if name == "Implementation" && imports.any?(&.starts_with?("import #{SDK}.types"))
            option(args, "name", 0, source).try { |value| literal(value, source) }.try { |value| names << value }
          end
          kind = KINDS[name]? || next
          next unless owner.empty? ? server_extension?(node, source, server_types) : receivers.includes?(owner)
          entry = capability(node, kind, name, args, source)
          entries << entry if entry
        end
      end
      names.uniq!
      if names.size == 1
        entries = entries.map { |entry| McpSdkCapability.new(entry.kind, entry.name, entry.resolved, entry.line, entry.params, entry.uri, names.first) }
      end
    end
    entries
  end

  private def call(node : Node, source : String) : {String, String, Array(Node)}?
    return unless TS.node_type(node) == "call_expression" && (ident = TS.first_named_arg(node))
    return unless TS.node_type(ident).in?("simple_identifier", "navigation_expression")
    owner, _, method = TS.node_text(ident, source).rpartition('.')
    args = [] of Node
    found = false
    TS.each_named_arg(node) do |suffix|
      next unless TS.node_type(suffix) == "call_suffix"
      list = TS.first_named_arg(suffix)
      next unless list && TS.node_type(list) == "value_arguments"
      found = true
      TS.each_named_arg(list) { |arg| args << arg if TS.node_type(arg) == "value_argument" }
    end
    {method, owner.rstrip('?'), args} if found
  end

  private def option(args : Array(Node), key : String, position : Int32, source : String) : Node?
    positional = [] of Node
    args.each do |argument|
      children = [] of Node
      TS.each_named_arg(argument) { |child| children << child }
      if children.size == 2 && TS.node_type(children[0]) == "simple_identifier"
        return children[1] if TS.node_text(children[0], source) == key
      elsif value = children.first?
        positional << value
      end
    end
    positional[position]?
  end

  private def literal(node : Node, source : String) : String?
    return unless TS.node_type(node) == "string_literal"
    text = TS.node_text(node, source)
    AST.quoted(text) unless text.matches?(/(?<!\\)\$[\w{]/)
  end

  private def server_receivers(root : Node, source : String, server_types : Array(String)) : Set(String)
    names = Set(String).new
    TS.walk(root) do |node|
      case TS.node_type(node)
      when "property_declaration", "parameter", "class_parameter"
        text = TS.node_text(node, source)
        # Properties may have visibility or lateinit modifiers before val/var.
        if match = text.match(/(?:\b(?:val|var)\s+|\A)(\w+)\s*(?::\s*([\w.]+)\??\s*(?:=|\z)|=\s*([\w.]+)\s*\()/m)
          names << match[1] if server_types.includes?(match[2]? || match[3]? || "")
        end
      end
    end
    names
  end

  private def server_extension?(node : Node, source : String, server_types : Array(String)) : Bool
    current = node
    while parent = TS.parent(current)
      if TS.node_type(parent) == "function_declaration"
        receiver = TS.first_named_arg(parent)
        return true if receiver && TS.node_type(receiver) == "user_type" && server_types.includes?(TS.node_text(receiver, source))
      end
      current = parent
    end
    false
  end

  private def capability(node : Node, kind : String, method : String, args : Array(Node), source : String) : McpSdkCapability?
    resource = kind == "resource"
    if (first = option(args, "", 0, source)) && (spec = call(first, source)) &&
       {"Tool", "Prompt", "Resource", "ResourceTemplate"}.includes?(spec[0])
      args = spec[2]
    end
    uri_node = resource ? option(args, method == "addResourceTemplate" ? "uriTemplate" : "uri", 0, source) : nil
    uri = uri_node.try { |value| literal(value, source) }
    name_node = option(args, "name", resource ? 1 : 0, source) || uri_node || return
    name = literal(name_node, source)
    fields = case kind
             when "tool"
               schema = option(args, "inputSchema", 2, source)
               schema ? tool_fields(schema, source) : [] of String
             when "prompt"
               prompt_args = option(args, "arguments", 2, source)
               prompt_args ? prompt_fields(prompt_args, source) : [] of String
             else
               [] of String
             end
    McpSdkCapability.new(kind, name || TS.node_text(name_node, source), !name.nil?, TS.node_start_row(node) + 1, fields, uri)
  end

  private def tool_fields(schema : Node, source : String) : Array(String)
    fields = [] of String
    info = call(schema, source) || return fields
    properties = option(info[2], "properties", 0, source) || return fields
    TS.walk(properties) do |node|
      next unless (put = call(node, source)) && put[0] == "put"
      next if inside_other_put?(node, properties, source)
      option(put[2], "", 0, source).try { |key| literal(key, source) }.try { |key| fields << key }
    end
    fields.uniq!
  end

  private def inside_other_put?(node : Node, properties : Node, source : String) : Bool
    current = node
    start = LibTreeSitter.ts_node_start_byte(properties)
    while parent = TS.parent(current)
      break if LibTreeSitter.ts_node_start_byte(parent) <= start
      return true if call(parent, source).try(&.[0]) == "put"
      current = parent
    end
    false
  end

  private def prompt_fields(arguments : Node, source : String) : Array(String)
    fields = [] of String
    TS.walk(arguments) do |node|
      next unless (argument = call(node, source)) && argument[0] == "PromptArgument"
      option(argument[2], "name", 0, source).try { |key| literal(key, source) }.try { |key| fields << key }
    end
    fields.uniq!
  end
end
