require "json"
require "./go_binding"

module Noir::GoMcpExtractor
  extend self

  alias TS = Noir::TreeSitter
  alias Node = LibTreeSitter::TSNode

  SDK     = "github.com/modelcontextprotocol/go-sdk/mcp"
  METHODS = {"AddTool" => "tool", "AddPrompt" => "prompt", "AddResource" => "resource", "AddResourceTemplate" => "resource"}

  record Registration, kind : String, name : String, name_resolved : Bool, line : Int32, server : String?,
    receiver : String, uri : String?, params : Array(String)

  def extract(source : String, file : String, structs : Noir::GoStructFields::Index) : Array(Registration)
    registrations = [] of Registration
    TS.parse_go(source) do |root|
      imports = Noir::GoCalleeExtractor.extract_import_aliases(root, source)
      qualifier = imports.key_for?(SDK)
      next unless qualifier
      next if qualifier.in?("_", ".")
      globals = global_servers(root, source, qualifier)
      TS.walk(root) do |call|
        next unless TS.node_type(call) == "call_expression" && (selector = call_selector(call))
        method = Noir::GoBinding.node_field(selector, "field", source)
        kind = METHODS[method]? || next
        receiver = Noir::GoBinding.node_field(selector, "operand", source)
        args = arguments(call)
        helper = receiver == qualifier
        next if helper && method != "AddTool"
        receiver = TS.node_text(args.shift, source) if helper && !args.empty?
        next unless (decl = args.first?) && (server = server_binding(receiver, call, source, qualifier, globals))
        decl = literal_node(decl, call, source)
        uri_field = method == "AddResourceTemplate" ? "URITemplate" : "URI"
        uri = kind == "resource" ? field_value(decl, uri_field, source).try { |node| literal_string(node, source) } : nil
        key = field_value(decl, "Name", source)
        literal_name = key ? literal_string(key, source) : uri
        name = literal_name || key.try { |node| TS.node_text(node, source) } || next
        params = case kind
                 when "tool"
                   schema = field_value(decl, "InputSchema", source)
                   properties = schema.try { |node| field_value(node, "Properties", source) || field_value(node, "properties", source) }
                   names = properties ? literal_keys(properties, source) : [] of String
                   if names.empty? && helper && (handler = args[1]?)
                     names = input_fields(handler, root, source, file, structs)
                   end
                   names
                 when "prompt"
                   prompt_args(decl, source)
                 else
                   [] of String
                 end
        registrations << Registration.new(kind, name, !literal_name.nil?, TS.node_start_row(call) + 1,
          server.empty? ? nil : server, receiver, uri, params)
      end
    end
    registrations
  end

  private def call_selector(call : Node) : Node?
    node = TS.field(call, "function") || return
    node = TS.first_named_child(node) || return if TS.node_type(node).in?("index_expression", "type_instantiation_expression")
    node if TS.node_type(node) == "selector_expression"
  end

  private def arguments(call : Node) : Array(Node)
    nodes = [] of Node
    TS.field(call, "arguments").try { |list| TS.each_named_arg(list) { |node| nodes << node } }
    nodes
  end

  # Empty is a typed receiver whose actual server name is outside this file.
  private def server_binding(receiver : String, call : Node, source : String, qualifier : String,
                             globals : Hash(String, String), depth : Int32 = 0) : String?
    return if depth > 4 || !receiver.matches?(Noir::GoBinding::IDENT)
    local = Noir::GoBinding.local(receiver, call, source) || return globals[receiver]?
    if expr = local.value
      if server = constructor_name(expr, source, qualifier)
        return server
      elsif TS.node_type(expr) == "identifier"
        return server_binding(TS.node_text(expr, source), local.declaration, source, qualifier, globals, depth + 1)
      end
    end
    "" if local.type.strip.lchop('*') == "#{qualifier}.Server"
  end

  private def global_servers(root : Node, source : String, qualifier : String) : Hash(String, String)
    result = {} of String => String
    TS.each_named_child(root) do |decl|
      next unless TS.node_type(decl) == "var_declaration"
      TS.walk(decl) do |spec|
        next unless TS.node_type(spec) == "var_spec"
        next unless parent = TS.parent(spec)
        parent = TS.parent(parent) if TS.node_type(parent) == "var_spec_list"
        next unless parent && LibTreeSitter.ts_node_start_byte(parent) == LibTreeSitter.ts_node_start_byte(decl)
        name = Noir::GoBinding.node_field(spec, "name", source)
        next if name.empty?
        if (list = TS.field(spec, "value")) && (value = TS.first_named_arg(list)) && (server = constructor_name(value, source, qualifier))
          result[name] = server
        elsif Noir::GoBinding.node_field(spec, "type", source).strip.lchop('*') == "#{qualifier}.Server"
          result[name] = ""
        end
      end
    end
    result
  end

  private def constructor_name(node : Node, source : String, qualifier : String) : String?
    return unless TS.node_type(node) == "call_expression" && (selector = call_selector(node))
    return unless Noir::GoBinding.node_field(selector, "operand", source) == qualifier &&
                  Noir::GoBinding.node_field(selector, "field", source) == "NewServer"
    implementation = arguments(node).first?
    implementation.try { |value| field_value(value, "Name", source) }.try { |name| literal_string(name, source) } || ""
  end

  private def literal_node(node : Node, call : Node, source : String) : Node
    return node unless TS.node_type(node) == "identifier"
    Noir::GoBinding.local(TS.node_text(node, source), call, source).try(&.value) || node
  end

  private def body(node : Node) : Node?
    node = TS.field(node, "operand") || return if TS.node_type(node) == "unary_expression"
    node = TS.first_named_child(node) || return if TS.node_type(node) == "literal_element"
    case TS.node_type(node)
    when "literal_value"     then node
    when "composite_literal" then TS.field(node, "body")
    end
  end

  private def literal_string(node : Node, source : String) : String?
    node = TS.first_named_child(node) || return if TS.node_type(node) == "literal_element"
    text = TS.node_text(node, source)
    case TS.node_type(node)
    when "interpreted_string_literal" then JSON.parse(text).as_s?
    when "raw_string_literal"         then text[1...-1]
    end
  rescue JSON::ParseException
    nil
  end

  private def field_value(node : Node, key : String, source : String) : Node?
    list = body(node) || return
    TS.each_named_child(list) do |pair|
      next unless (name = TS.field(pair, "key")) && (value = TS.field(pair, "value"))
      return TS.first_named_child(value) || value if TS.node_text(name, source) == key || literal_string(name, source) == key
    end
    nil
  end

  private def literal_keys(node : Node, source : String) : Array(String)
    result = [] of String
    body(node).try do |list|
      TS.each_named_child(list) do |pair|
        if key = TS.field(pair, "key")
          literal_string(key, source).try { |name| result << name }
        end
      end
    end
    result
  end

  private def prompt_args(decl : Node, source : String) : Array(String)
    result = [] of String
    field_value(decl, "Arguments", source).try { |args| body(args) }.try do |list|
      TS.each_named_child(list) do |arg|
        field_value(arg, "Name", source).try { |name| literal_string(name, source) }.try { |name| result << name }
      end
    end
    result
  end

  private def input_fields(handler : Node, root : Node, source : String, file : String, structs : Noir::GoStructFields::Index) : Array(String)
    if TS.node_type(handler) == "identifier"
      name = TS.node_text(handler, source)
      TS.each_named_child(root) do |decl|
        handler = decl if TS.node_type(decl) == "function_declaration" && Noir::GoBinding.node_field(decl, "name", source) == name
      end
    end
    types = [] of String
    TS.field(handler, "parameters").try do |params|
      TS.each_named_child(params) do |param|
        types << Noir::GoBinding.node_field(param, "type", source) if TS.node_type(param) == "parameter_declaration"
      end
    end
    return [] of String unless type = types[2]?
    Noir::GoBinding.params("json", "MCP", Noir::GoBinding::Destination.new(type, file), structs)
      .reject { |param| param.tags.any? { |tag| tag.name == "unresolved" } }.map(&.name)
  end
end
