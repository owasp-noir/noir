require 'webrick'
require 'rack/utils'

server = WEBrick::HTTPServer.new(Port: 8080)
server.mount_proc('/inputs') do |req, res|
  case req.request_method
  when 'GET'
    incoming = req
    fields = incoming.query
    fields[:page]
    fields ||= (incoming = nil)
    incoming.query['cursor']
  when 'POST'
    data = Rack::Utils.parse_nested_query(req.body)
    data.fetch(:user)
  end
end
