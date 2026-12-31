require 'roda'
require 'json'

class App < Roda
  route do |r|
    r.get 'copy' do
      incoming = r.dup
      fields = false ? {} : incoming.params.to_h
      fields.values_at(*['page', 'sort'])
      unless true
        incoming.cookies['ghost']
      end
    end

    r.post 'payload' do
      fields = JSON.parse(r.body.gets).dup
      fields[*['name']]
      begin
        query = r.params
      end while false
      query.delete('mode')
    end
  end
end
