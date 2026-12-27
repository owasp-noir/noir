require 'roda'
require 'json'

class App < Roda
  route do |r|
    r.get 'query' do
      incoming = r
      fields = incoming.GET
      fields[:page]
      incoming.env['HTTP_X_TRACE']
      fields ||= r.cookies[:unused]
      query, jar = [r.GET, r.cookies]
      query[:cursor]
      jar[:sid]
    end
    r.post 'payload' do
      incoming = r
      data = JSON.load(incoming.body)
      data.slice(:title, :author)
      data = {}
      data[:ghost]
    end
  end
end
