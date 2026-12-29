require "./python_source_index"

class Noir::FastStream
  record Subscription, protocol : String, destination : String, line : Int32, fields : Array(String), handler : PythonSourceIndex::Declaration

  BROKERS = {
    "faststream.kafka.KafkaBroker"     => "kafka",
    "faststream.confluent.KafkaBroker" => "kafka",
    "faststream.rabbit.RabbitBroker"   => "amqp",
    "faststream.nats.NatsBroker"       => "nats",
    "faststream.redis.RedisBroker"     => "redis",
    "faststream.mqtt.MQTTBroker"       => "mqtt",
  }
  DESTINATIONS = {
    "amqp" => %w[queue], "redis" => %w[channel list stream],
    "nats" => %w[subject], "mqtt" => %w[topic],
  }
  NAMED_DESTINATIONS = %w[faststream.rabbit.RabbitQueue faststream.redis.PubSub faststream.redis.ListSub faststream.redis.StreamSub faststream.kafka.Topic]

  @calls : Hash(Int32, PythonSourceIndex::Call)

  def initialize(@index : PythonSourceIndex)
    @calls = @index.calls.to_h { |call| {call.start_byte, call} }
  end

  def subscriptions : Array(Subscription)
    result = [] of Subscription
    @index.calls.each do |call|
      next if call.branch.inactive? || call.name != "subscriber"
      row = call.definition_row || next
      fn = @index.function_rows[row]? || next
      broker = assigned_call(call.receiver, call) || next
      target = imported(broker) || next
      protocol = BROKERS[target]? || next
      fields = payload(fn)
      destinations(protocol, call).each do |arg|
        name = destination(arg, call) || next
        next if name.empty?
        result << Subscription.new(protocol, name, call.row + 1, fields, fn)
      end
    end
    result
  end

  private def imported(call)
    @index.import_target(call.callee, call.scope, call.row)
  end

  private def assigned_call(name, call)
    value = @index.visible_binding(name, call.scope, call.row)
    return unless value.is_a?(PythonSourceIndex::Assignment)
    @calls[value.start_byte]? unless value.conditional
  end

  # Kafka takes multiple positional topics. Rabbit's second positional
  # argument is an exchange, and NATS uses it for the queue group.
  private def destinations(protocol, call)
    return call.args.select(&.keyword.nil?) if protocol == "kafka"
    keys = DESTINATIONS[protocol]
    call.args.first(1).select(&.keyword.nil?) + call.args.select { |arg| keys.includes?(arg.keyword) }
  end

  private def destination(arg, call) : String?
    return arg.literal if arg.literal
    constructor = @calls[arg.start_byte]?
    if !constructor && (name = arg.reference)
      binding = @index.visible_binding(name, call.scope, call.row)
      return unless binding.is_a?(PythonSourceIndex::Assignment)
      return if binding.conditional
      return binding.literal if binding.literal
      constructor = @calls[binding.start_byte]?
    end
    return unless constructor && NAMED_DESTINATIONS.includes?(imported(constructor))
    constructor.argument(0, "name").try(&.literal)
  end

  private def payload(fn)
    fields = [] of String
    fn.params.each do |param|
      next if param.name.in?("self", "cls") || param.name.starts_with?('*')
      type = @index.import_target(param.type, fn.scope, fn.row)
      next if type.try(&.starts_with?("faststream."))
      default = param.default.partition('(')[0]
      injection = @index.import_target(default, fn.scope, fn.row)
      next if injection.in?("faststream.Context", "faststream.Depends", "faststream.Header", "faststream.Path")
      binding = @index.visible_binding(param.type, fn.scope, fn.row)
      if binding.is_a?(PythonSourceIndex::Declaration) && binding.bases.any? { |base| @index.import_target(base, binding.scope, binding.row) == "pydantic.BaseModel" }
        @index.fields.each do |field|
          fields << field.name if field.scope == binding.row && !field.name.starts_with?('_')
        end
      else
        fields << param.name
      end
    end
    fields.uniq!
  end
end
