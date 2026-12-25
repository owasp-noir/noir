require 'webrick'
server = WEBrick::HTTPServer.new
server.mount_proc %Q{/lookup/\x61} do |incoming, response|
  incoming.query.values_at('q', 'page')
  incoming.header.fetch_values('X-One', 'X-Two')
end
class PayloadServlet < WEBrick::HTTPServlet::AbstractServlet
  def do_POST(payload_req = nil, response = nil)
    data = JSON.parse((payload_req.body).to_s)
    data.fetch_values('title', 'author')
  end
end
server.mount '/payload', PayloadServlet
