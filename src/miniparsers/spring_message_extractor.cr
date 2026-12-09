require "./java_parameter_extractor_ts"
require "../utils/jvm_literal"

module Noir::SpringMessageExtractor
  extend self

  alias TS = Noir::TreeSitter
  alias Java = Noir::TreeSitterJavaParameterExtractor

  LISTENERS = {
    "org.springframework.kafka.annotation.KafkaListener"           => {"kafka", {"topics", "topicPattern"}},
    "org.springframework.amqp.rabbit.annotation.RabbitListener"    => {"amqp", {"queues", "queuesToDeclare"}},
    "io.awspring.cloud.sqs.annotation.SqsListener"                 => {"sqs", {"queueNames", "value"}},
    "org.springframework.cloud.aws.messaging.listener.SqsListener" => {"sqs", {"queueNames", "value"}},
  }

  record Listener, protocol : String, destination : String, resolved : Bool, line : Int32,
    handler_name : String, handler_line : Int32, inputs : Array(String)

  def extract(source : String) : Array(Listener)
    listeners = [] of Listener
    TS.parse_java(source) do |root|
      imports = Java.extract_imports_from(root, source)
      TS.walk(root) do |method|
        next unless TS.node_type(method) == "method_declaration" && (name = TS.field(method, "name"))
        modifiers = TS.first_named_child(method)
        next unless modifiers && TS.node_type(modifiers) == "modifiers"
        TS.each_named_child(modifiers) do |decorator|
          next unless TS.node_type(decorator) == "annotation"
          next unless key = TS.field(decorator, "name")
          written = TS.node_text(key, source)
          entry = LISTENERS.find do |qualified, _|
            owner, _, simple = qualified.rpartition('.')
            written == qualified || (written == simple && imports.any? { |imp| imp.wildcard? ? imp.path == owner : imp.path == qualified })
          end
          next unless entry && (args = TS.field(decorator, "arguments"))
          protocol, keys = entry[1]
          inputs = payload_types(method, source)
          TS.each_named_child(args) do |arg|
            next if TS.node_type(arg).ends_with?("comment")
            resolved = true
            queues_to_declare = false
            if TS.node_type(arg) == "element_value_pair"
              next unless (key = TS.field(arg, "key")) && (option_value = TS.field(arg, "value"))
              option = TS.node_text(key, source)
              next unless keys.includes?(option)
              arg = option_value
              resolved = option != "topicPattern"
              queues_to_declare = option == "queuesToDeclare"
            else
              next unless keys.includes?("value")
            end
            values(arg).each do |value|
              value = declared_queue(value, source) || value if queues_to_declare
              text = TS.node_text(value, source)
              literal = TS.node_type(value) == "string_literal" ? Noir::JvmLiteral.value_of(text) : ""
              known = resolved && !literal.empty? && !literal.matches?(/\\|[$#]\{/)
              destination = literal.presence || text
              next if destination.empty?
              listeners << Listener.new(protocol, destination, known, TS.node_start_row(decorator) + 1,
                TS.node_text(name, source), TS.node_start_row(name) + 1, inputs)
            end
          end
        end
      end
    end
    listeners
  end

  private def declared_queue(node : LibTreeSitter::TSNode, source : String) : LibTreeSitter::TSNode?
    return unless TS.node_type(node) == "annotation" && (args = TS.field(node, "arguments"))
    TS.each_named_child(args) do |arg|
      return arg if TS.node_type(arg) == "string_literal"
      key = TS.field(arg, "key")
      return TS.field(arg, "value") if key && TS.node_text(key, source).in?("name", "value")
    end
    nil
  end

  private def values(node : LibTreeSitter::TSNode) : Array(LibTreeSitter::TSNode)
    return [node] unless TS.node_type(node) == "element_value_array_initializer"
    result = [] of LibTreeSitter::TSNode
    TS.each_named_child(node) { |item| result << item unless TS.node_type(item).ends_with?("comment") }
    result
  end

  private def payload_types(method : LibTreeSitter::TSNode, source : String) : Array(String)
    types = [] of String
    return types unless params = TS.field(method, "parameters")
    TS.each_named_child(params) do |param|
      next unless type = TS.field(param, "type")
      written = TS.node_text(param, source)
      next if written.matches?(/@(?:[\w.]+\.)?(?:Header|Headers|DestinationVariable)\b/)
      types << TS.node_text(type, source)
    end
    types
  end
end
