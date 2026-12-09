require "./entry_point_syntax"
require "./go_binding"

module Noir::GoMessageExtractor
  extend self
  alias AST = Noir::EntryPointSyntax
  alias TS = Noir::TreeSitter
  alias Node = LibTreeSitter::TSNode
  alias Binding = Noir::GoBinding

  NATS         = "github.com/nats-io/nats.go"
  PUBSUB       = {"cloud.google.com/go/pubsub", "cloud.google.com/go/pubsub/v2"}
  NATS_METHODS = {"Subscribe", "QueueSubscribe", "SubscribeSync", "QueueSubscribeSync", "ChanSubscribe", "ChanQueueSubscribe"}

  record Listener, protocol : String, destination : String, resolved : Bool, line : Int32, fields : Array(String), handler : String?

  def extract(source : String, path : String, structs : GoStructFields::Index) : Array(Listener)
    listeners = [] of Listener
    TS.parse_go(source) do |root|
      imports = GoCalleeExtractor.extract_import_aliases(root, source)
      nats = imports.key_for?(NATS)
      pubsub = PUBSUB.compact_map { |package| imports.key_for?(package) }.first?
      next unless nats || pubsub
      json = imports.key_for?("encoding/json")
      handlers = {} of String => Node
      TS.each_named_child(root) do |item|
        handlers[AST.field_text(item, "name", source)] = item if TS.node_type(item) == "function_declaration"
      end
      TS.walk(root) do |node|
        next unless selector = selector(node)
        method = AST.field_text(selector, "field", source)
        receiver = AST.field_text(selector, "operand", source)
        args = AST.arguments(node)
        if nats && NATS_METHODS.includes?(method) && nats_receiver?(receiver, node, source, nats)
          next unless destination = args[0]?
          callback = case method
                     when "Subscribe"      then args[1]?
                     when "QueueSubscribe" then args[2]?
                     end
          listeners << listener("nats", TS.node_text(destination, source), node, callback, handlers, source, path, json, structs)
        elsif pubsub && method == "Receive" && (destination = pubsub_destination(receiver, node, source, pubsub))
          listeners << listener("pubsub", destination, node, args[1]?, handlers, source, path, json, structs)
        end
      end
    end
    listeners
  end

  private def selector(node : Node) : Node?
    return unless TS.node_type(node) == "call_expression" && (function = TS.field(node, "function"))
    function if TS.node_type(function) == "selector_expression"
  end

  private def nats_receiver?(name : String, at : Node, source : String, sdk : String, depth = 0) : Bool
    return false if depth > 4
    local = Binding.local(name, at, source)
    return false unless local
    return true if local.type.lchop('*').in?("#{sdk}.Conn", "#{sdk}.JetStreamContext")
    value = local.value
    return false unless value && (function = selector(value))
    receiver = AST.field_text(function, "operand", source)
    method = AST.field_text(function, "field", source)
    (receiver == sdk && method.in?("Connect", "NewEncodedConn")) ||
      (method == "JetStream" && nats_receiver?(receiver, value, source, sdk, depth + 1))
  end

  private def pubsub_destination(receiver : String, at : Node, source : String, sdk : String) : String?
    binding = Binding.local(receiver, at, source)
    value = binding.try(&.value)
    if operand = value || TS.field(at, "function").try { |function| TS.field(function, "operand") }
      if function = selector(operand)
        client = AST.field_text(function, "operand", source)
        if AST.field_text(function, "field", source).in?("Subscriber", "Subscription", "SubscriptionInProject") &&
           pubsub_client?(client, operand, source, sdk)
          return AST.arguments(operand).first?.try { |arg| TS.node_text(arg, source) }
        end
      end
    end
    receiver if binding.try(&.type.lchop('*')).in?("#{sdk}.Subscription", "#{sdk}.Subscriber")
  end

  private def pubsub_client?(name : String, at : Node, source : String, sdk : String) : Bool
    local = Binding.local(name, at, source)
    return false unless local
    return true if local.type.lchop('*') == "#{sdk}.Client"
    constructor = local.value.try { |node| selector(node) }
    !!(constructor && AST.field_text(constructor, "operand", source) == sdk && AST.field_text(constructor, "field", source) == "NewClient")
  end

  private def listener(protocol : String, destination : String, node : Node, callback : Node?, handlers : Hash(String, Node),
                       source : String, path : String, json : String?, structs : GoStructFields::Index) : Listener
    literal = destination.starts_with?('`') && destination.ends_with?('`') ? destination[1...-1] : AST.quoted(destination)
    handler_name = callback && TS.node_type(callback) == "identifier" ? TS.node_text(callback, source) : nil
    callback = handlers[handler_name]? || callback if handler_name
    fields = callback && json ? payload_fields(callback, source, path, json, structs) : [] of String
    Listener.new(protocol, literal || destination, !literal.nil?, TS.node_start_row(node) + 1, fields, handler_name)
  end

  private def payload_fields(handler : Node, source : String, path : String, json : String, structs : GoStructFields::Index) : Array(String)
    fields = [] of String
    parameters = TS.field(handler, "parameters") || return fields
    message = [] of String
    TS.each_named_arg(parameters) do |param|
      type = AST.field_text(param, "type", source)
      next unless type.ends_with?(".Msg") || type.ends_with?(".Message")
      name = AST.field_text(param, "name", source)
      message << "#{name}.Data" unless name.empty?
    end
    return fields if message.empty?
    body = TS.field(handler, "body") || return fields
    TS.walk(body) do |call|
      next unless (function = selector(call)) && AST.field_text(function, "operand", source) == json &&
                  AST.field_text(function, "field", source) == "Unmarshal"
      args = AST.arguments(call)
      next unless (data = args[0]?) && (target = args[1]?) && message.includes?(TS.node_text(data, source))
      dest = Binding.destination(TS.node_text(target, source), call, source, path, Binding::Arguments.new)
      next unless dest
      fields.concat(Binding.params("json", "SUBSCRIBE", dest, structs).reject { |param| param.tags.any? { |tag| tag.name == "unresolved" } }.map(&.name))
    end
    fields.uniq!
  end
end
