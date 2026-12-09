require "./entry_point_syntax"
require "./mcp_sdk_capability"

module Noir::JavaMcpExtractor
  extend self
  alias AST = Noir::EntryPointSyntax
  alias TS = Noir::TreeSitter
  alias Node = LibTreeSitter::TSNode

  SDK   = "io.modelcontextprotocol."
  TYPES = {"Tool" => "tool", "Prompt" => "prompt", "Resource" => "resource", "ResourceTemplate" => "resource"}

  def extract(source : String) : Array(McpSdkCapability)
    results = [] of McpSdkCapability
    TS.parse_java(source) do |root|
      imports = Set(String).new
      TS.each_named_child(root) do |node|
        next unless TS.node_type(node) == "import_declaration"
        path = TS.node_text(node, source).sub(/\Aimport\s+/, "").rchop(';')
        imports << path if path.starts_with?(SDK)
      end
      next if imports.empty? && !source.includes?("#{SDK}server.McpServer")
      values = named_values(root, source)
      server_names = [] of String
      TS.walk(root) do |node|
        if TS.node_type(node) == "method_invocation" && AST.field_text(node, "name", source) == "serverInfo"
          if named = AST.arguments(node).first?
            literal(resolve(named, values, source), source).try { |value| server_names << value }
          end
        end
        registration = definition(node, imports, source)
        next unless registration
        type, arg = registration
        target = resolve(arg, values, source)
        next unless entry = capability(type, target, values, source, imports)
        results << McpSdkCapability.new(entry.kind, entry.name, entry.resolved, TS.node_start_row(node) + 1, entry.params, entry.uri)
      end
      server_names.uniq!
      if server_names.size == 1
        results = results.map do |entry|
          McpSdkCapability.new(entry.kind, entry.name, entry.resolved, entry.line, entry.params, entry.uri, server_names.first)
        end
      end
    end
    results.uniq { |entry| {entry.kind, entry.name, entry.uri, entry.params} }
  end

  private def named_values(root : Node, source : String) : Hash(String, Node)
    values = {} of String => Node
    ambiguous = Set(String).new
    TS.walk(root) do |node|
      next unless TS.node_type(node) == "variable_declarator"
      name = AST.field_text(node, "name", source)
      if values.has_key?(name)
        ambiguous << name
      elsif value = TS.field(node, "value")
        values[name] = value
      end
    end
    ambiguous.each { |name| values.delete(name) }
    values
  end

  private def resolve(node : Node, values : Hash(String, Node), source : String) : Node
    current = node
    seen = Set(String).new
    while TS.node_type(current) == "identifier" && seen.size < 8
      name = TS.node_text(current, source)
      break unless seen.add?(name) && (value = values[name]?)
      current = value
    end
    current
  end

  private def definition(node : Node, imports : Set(String), source : String) : {String, Node}?
    args = AST.arguments(node)
    arg = args.first? || return
    case TS.node_type(node)
    when "object_creation_expression"
      type = AST.field_text(node, "type", source)
      if kind = feature_type(type, imports)
        return {kind, arg}
      end
    when "method_invocation"
      name = AST.field_text(node, "name", source)
      receiver = AST.field_text(node, "object", source)
      if name == "of"
        kind = feature_type(receiver, imports)
        return {kind, arg} if kind
      elsif name.in?("tool", "prompt", "resource", "resourceTemplate")
        type = name[0].upcase.to_s + name[1..]
        head = receiver.partition('(')[0].rpartition('.')[0]
        if feature_type(head, imports) == type ||
           receiver.matches?(/\A(?:io\.modelcontextprotocol\.server\.)?McpServer\s*\.\s*(?:sync|async)\s*\(/) &&
           sdk_type?(head, "McpServer", imports)
          return {type, arg}
        end
      end
    end
    nil
  end

  private def feature_type(type : String, imports : Set(String)) : String?
    simple = type.split('.').last
    if found = simple.match(/\A(?:Sync|Async)(Tool|Prompt|ResourceTemplate|Resource)Specification\z/)
      return found[1] if sdk_type?(type, simple, imports)
    elsif found = simple.match(/\AMcp(?:Sync|Async)(Tool|Prompt|ResourceTemplate|Resource)\z/)
      return found[1] if sdk_type?(type, simple, imports)
    end
    nil
  end

  private def sdk_type?(type : String, simple : String, imports : Set(String)) : Bool
    return true if type.starts_with?(SDK) && type.ends_with?(".#{simple}")
    parts = type.split('.')
    head = parts.first
    return false if head.empty?
    imports.any? do |path|
      path.ends_with?(".#{head}") ||
        (path.ends_with?(".*") && (parts.size == 1 || head.in?("McpSchema", "McpServerFeatures")))
    end
  end

  private def capability(type : String, definition : Node, values : Hash(String, Node), source : String,
                         imports : Set(String)) : McpSdkCapability?
    args = [] of Node
    options = {} of String => Node
    builder = false
    if TS.node_type(definition) == "object_creation_expression"
      return unless sdk_type?(AST.field_text(definition, "type", source), type, imports) &&
                    AST.field_text(definition, "type", source).split('.').last == type
      args = AST.arguments(definition)
    else
      current = definition
      while TS.node_type(current) == "method_invocation"
        selector = AST.field_text(current, "name", source)
        if selector == "builder"
          owner = AST.field_text(current, "object", source)
          return unless owner.split('.').last == type && sdk_type?(owner, type, imports)
          args = AST.arguments(current)
          builder = true
          break
        end
        AST.arguments(current).first?.try { |arg| options.put_if_absent(selector, arg) }
        current = TS.field(current, "object") || break
      end
      return unless builder
    end

    kind = TYPES[type]
    resource = kind == "resource"
    uri_node = resource ? options[type == "ResourceTemplate" ? "uriTemplate" : "uri"]? || args[0]? : nil
    name_node = options["name"]? || args[resource ? 1 : 0]? || uri_node || return
    uri = uri_node.try { |value| literal(resolve(value, values, source), source) }
    name = literal(resolve(name_node, values, source), source)
    fields = case kind
             when "tool"
               schema = options["inputSchema"]? || args[builder ? 1 : 2]?
               schema ? schema_fields(resolve(schema, values, source), values, source) : [] of String
             when "prompt"
               list = options["arguments"]? || args[2]?
               list ? prompt_fields(resolve(list, values, source), values, source) : [] of String
             else
               [] of String
             end
    McpSdkCapability.new(kind, name || TS.node_text(name_node, source), !name.nil?, TS.node_start_row(definition) + 1, fields, uri)
  end

  private def literal(node : Node, source : String) : String?
    return unless TS.node_type(node) == "string_literal"
    text = TS.node_text(node, source)
    if text.starts_with?(%(""")) && text.ends_with?(%("""))
      text[3...-3].strip
    else
      AST.quoted(text)
    end
  end

  private def schema_fields(node : Node, values : Hash(String, Node), source : String) : Array(String)
    if text = literal(node, source)
      return AST.schema_fields(text)
    end
    if TS.node_type(node) == "object_creation_expression" && AST.field_text(node, "type", source).split('.').last == "JsonSchema"
      if properties = AST.arguments(node)[1]?
        return map_entries(resolve(properties, values, source), values, source).keys
      end
    end
    properties = map_entries(node, values, source)["properties"]?
    properties ? map_entries(resolve(properties, values, source), values, source).keys : [] of String
  end

  private def map_entries(node : Node, values : Hash(String, Node), source : String) : Hash(String, Node)
    entries = {} of String => Node
    return entries unless TS.node_type(node) == "method_invocation" && AST.field_text(node, "object", source).in?("Map", "java.util.Map")
    if AST.field_text(node, "name", source) == "of"
      AST.arguments(node).each_slice(2) do |pair|
        next unless (key = pair[0]?) && (value = pair[1]?) && (name = literal(resolve(key, values, source), source))
        entries[name] = value
      end
    end
    entries
  end

  private def prompt_fields(list : Node, values : Hash(String, Node), source : String) : Array(String)
    results = [] of String
    TS.walk(list) do |node|
      arg = case TS.node_type(node)
            when "object_creation_expression"
              if AST.field_text(node, "type", source).split('.').last == "PromptArgument"
                AST.arguments(node).first?
              end
            when "method_invocation"
              if AST.field_text(node, "object", source).split('.').last == "PromptArgument" &&
                 AST.field_text(node, "name", source) == "builder"
                AST.arguments(node).first?
              end
            end
      if arg && (name = literal(resolve(arg, values, source), source))
        results << name
      end
    end
    results.uniq!
  end
end
