require 'webrick'
require 'json'

server = WEBrick::HTTPServer.new(Port: 8080)
server.mount_proc('/copy') do |req, res|
  fields = req.query.to_h.freeze
  fields.fetch('page', '1')
  req.header.clone['x-trace']
  if false
    req.query['ghost']
  end
end

server.mount_proc('/payload') do |req, res|
  case req.request_method
  when 'POST'
    if req.body
      fields = JSON.parse(req.body.to_str).freeze
      fields.fetch('name')
    else
      req.query['fallback']
    end
    begin
      query = req.query
    end until true
    query.delete('mode')
  end
end
