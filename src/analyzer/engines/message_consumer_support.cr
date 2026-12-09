require "uri"
require "../../models/endpoint"

module MessageConsumerSupport
  def message_consumer(protocol : String, destination : String, resolved : Bool, path : String, line : Int32,
                       fields : Array(String), *, handler : String? = nil, handler_line : Int32? = nil)
    address = URI.encode_path_segment(destination)
    params = fields.uniq.map { |name| Param.new(name, "", "json") }
    endpoint = Endpoint.new("#{protocol}:///#{address}", "SUBSCRIBE", params, Details.new(PathInfo.new(path, line)))
    endpoint.protocol = protocol
    endpoint.kind = "message-consumer"
    endpoint.handler = Handler.new(handler, path, handler_line || line) if handler
    endpoint.metadata = {"destination" => destination}
    endpoint.mark_resolution("destination") unless resolved
    endpoint
  end
end
