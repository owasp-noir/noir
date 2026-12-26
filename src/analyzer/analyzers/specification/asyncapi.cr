require "../../engines/specification_engine"

module Analyzer::Specification
  # AsyncAPI 2.x / 3.x analyzer.
  #
  # Maps event-driven channels to endpoints:
  #   * 2.x — `channels.<name>.{publish,subscribe}` → one endpoint per
  #     (channel, operation). Operation becomes the method-like field
  #     ("PUBLISH" / "SUBSCRIBE"). Message payloads and headers supply
  #     body and header fields.
  #   * 3.x — `operations.<id>` with `action: send|receive` referencing
  #     a `channels.<name>` entry. Method becomes "SEND" / "RECEIVE".
  #     The channel's `address` (or the channel key as fallback) is the
  #     path.
  #
  # The selected channel's or first server's `protocol` (kafka, mqtt, ws, amqp, nats, http, …)
  # is surfaced on the endpoint so DAST consumers can route accordingly.
  class AsyncApi < SpecificationEngine
    analyzer_for "asyncapi"

    # Operation keys on `channels` entries (2.x).
    OPERATIONS_2X = {"publish", "subscribe"}

    # Include possible fields of every alternative without implying that
    # they are all required or descending into a negated schema.
    COMPOSITIONS = {"allOf", "oneOf", "anyOf"}

    def analyze
      each_spec_file_with_details(Noir::LocatorKeys::ASYNCAPI_JSON) do |path, details|
        process(SpecDoc.new(yaml_node(parse_json_lenient(read_file_content(path))), path), details)
      end
      each_spec_file_with_details(Noir::LocatorKeys::ASYNCAPI_YAML) do |path, details|
        process(SpecDoc.new(parse_spec_yaml(read_file_content(path)), path), details)
      end
      @result
    end

    # Keep one node type along a reference chain, which can switch between
    # JSON and YAML at any hop. Preserve the JSON parser's scalar types.
    private def yaml_node(node : JSON::Any) : YAML::Any
      case value = node.raw
      when Hash
        YAML::Any.new(value.to_h { |key, item| {YAML::Any.new(key), yaml_node(item)} })
      when Array
        YAML::Any.new(value.map { |item| yaml_node(item) })
      else
        YAML::Any.new(value)
      end
    end

    # Each relative ref belongs to the document containing it. The same
    # pointer can be used independently in two different files.
    private def follow(doc : SpecDoc(YAML::Any), node : YAML::Any, seen = Set(String).new) : Tuple(YAML::Any, SpecDoc(YAML::Any))?
      while ref = node.as_h?.try(&.["$ref"]?).try(&.as_s?)
        return unless seen.add?(ref_key(doc, ref))
        target = resolve_ref_yaml(doc, ref) || return
        node, doc = target
      end
      {node, doc}
    end

    private def process(doc, details : Details)
      root = doc.root
      servers = root["servers"]?.try(&.as_h?)
      protocol = nil
      servers.try &.each_value do |entry|
        protocol = server_protocol(doc, entry)
        break if protocol
      end
      if root["asyncapi"]?.try(&.as_s?).to_s.starts_with?("3.")
        root["operations"]?.try(&.as_h?).try &.each_value do |entry|
          operation, owner = follow(doc, entry) || next
          process_operation(owner, operation, protocol, details)
        end
      else
        root["channels"]?.try(&.as_h?).try &.each do |key, entry|
          channel, owner = follow(doc, entry) || next
          fields = channel.as_h? || next
          OPERATIONS_2X.each do |verb|
            operation = fields[verb]?.try(&.as_h?) || next
            push_endpoint(key.to_s, verb.upcase, protocol, details) do |params|
              operation["message"]?.try { |msg| collect_message(owner, msg, params) }
            end
          end
        end
      end
    end

    private def server_protocol(doc, entry) : String?
      server, _ = follow(doc, entry) || return
      server.as_h?.try(&.["protocol"]?).try(&.as_s?)
    end

    private def process_operation(doc, operation, protocol : String?, details : Details)
      fields = operation.as_h? || return
      method = case fields["action"]?.try(&.as_s?)
               when "send"    then "SEND"
               when "receive" then "RECEIVE"
               else                return
               end

      emit_channel(doc, fields, method, protocol, details)
      # A reply is an operation in the opposite direction, with its own
      # channel and message selection. A runtime reply address alone
      # cannot supply a static channel.
      reply = fields["reply"]? || return
      resolved, owner = follow(doc, reply) || return
      reply_fields = resolved.as_h? || return
      emit_channel(owner, reply_fields, method == "SEND" ? "RECEIVE" : "SEND", protocol, details, reply: true)
    end

    private def emit_channel(doc, fields, method : String, protocol : String?, details : Details, *, reply : Bool = false)
      entry = fields["channel"]? || return
      channel, owner = follow(doc, entry) || return
      channel_h = channel.as_h? || return
      address = channel_h["address"]?.try(&.as_s?)
      channel_ref = entry.as_h?.try(&.["$ref"]?).try(&.as_s?)
      # A reply channel with no known address (e.g. address: null and a
      # replyTo header) cannot be reached by sending to its component key.
      address ||= channel_name_from_ref(channel_ref) if channel_ref && !reply
      return if address.nil? || address.empty?

      # A channel can select a different transport from the first server
      # of a multi-server application.
      if servers = channel_h["servers"]?.try(&.as_a?)
        protocol = nil
        servers.each do |server|
          protocol = server_protocol(owner, server)
          break if protocol
        end
      end

      push_endpoint(address, method, protocol, details) do |params|
        # Explicit selection (including an empty list) takes precedence over
        # the channel's messages. The two lists may live in different files.
        if selected_list = fields["messages"]?.try(&.as_a?)
          selected_list.each do |message|
            # A pointer through a channel alias cannot be walked on the raw
            # document. Continue from the resolved channel in its own file.
            ref = message.as_h?.try(&.["$ref"]?).try(&.as_s?)
            if channel_ref && channel_ref.includes?('#') && ref && ref.starts_with?("#{channel_ref}/messages/")
              _, pointer = split_ref(ref)
              _, prefix = split_ref(channel_ref)
              if target = resolve_pointer_yaml(channel, pointer.lchop(prefix))
                collect_message(owner, target, params)
                next
              end
            end
            collect_message(doc, message, params)
          end
        elsif selected = fields["messages"]?
          collect_messages(doc, selected, params)
        elsif messages = channel_h["messages"]?
          collect_messages(owner, messages, params)
        end
        query = channel_h["bindings"]?.try(&.as_h?).try(&.["ws"]?).try(&.as_h?).try(&.["query"]?)
        collect_schema(owner, query, "query", params) if query
      end
    end

    private def collect_messages(doc, node, params)
      if list = node.as_a?
        list.each { |message| collect_message(doc, message, params) }
      elsif entries = node.as_h?
        entries.each_value { |message| collect_message(doc, message, params) }
      end
    end

    private def collect_message(doc, entry, params, seen = Set(String).new) : Nil
      message, owner = follow(doc, entry, seen) || return
      fields = message.as_h? || return
      if choices = fields["oneOf"]?.try(&.as_a?)
        choices.each { |choice| collect_message(owner, choice, params, seen) }
        return
      end

      fields["payload"]?.try { |payload| collect_schema(owner, payload, "json", params) }
      fields["headers"]?.try { |headers| collect_schema(owner, headers, "header", params) }
      fields["traits"]?.try(&.as_a?).try &.each do |item|
        trait, origin = follow(owner, item) || next
        headers = trait.as_h?.try(&.["headers"]?) || next
        collect_schema(origin, headers, "header", params)
      end
    end

    private def collect_schema(doc, entry, location : String, params, seen = Set(String).new) : Nil
      schema, owner = follow(doc, entry, seen) || return
      fields = schema.as_h? || return
      if fields["schemaFormat"]? && (inner = fields["schema"]?)
        collect_schema(owner, inner, location, params, seen)
        return
      end

      fields["properties"]?.try(&.as_h?).try &.each_key do |name|
        add_param(params, name.to_s, location)
      end
      COMPOSITIONS.each do |key|
        next unless branches = fields[key]?.try(&.as_a?)
        branches.each { |branch| collect_schema(owner, branch, location, params, seen) }
      end
    end

    private def channel_name_from_ref(ref : String) : String
      _, pointer = split_ref(ref)
      segments = pointer.split('/')
      return "" unless segments.size == 3 && segments[1] == "channels"
      segments[2].gsub("~1", "/").gsub("~0", "~")
    end

    private def push_endpoint(channel : String, method : String, protocol : String?, details : Details, &)
      params = [] of Param
      Noir::URLPath.each_name(channel, Noir::URLPath::BRACE_WORD) do |name|
        add_param(params, name, "path", required: true)
      end
      yield params
      endpoint = if params.empty?
                   Endpoint.new(channel, method, details)
                 else
                   Endpoint.new(channel, method, params, details)
                 end
      endpoint.protocol = protocol if protocol && !protocol.empty?
      @result << endpoint
    end
  end
end
