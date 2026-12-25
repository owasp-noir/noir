require 'sinatra'
namespace %Q{/\x61pi} do
  get %Q{/items/\u0061} do
    ignored = ->(params = {}) { params[:ghost] }
    params.values_at(:q, :"\x70age")
    cookies.fetch_values(:session, :csrf)
  end
  post '/payload' do
    data = (JSON.parse((request.body).read))
    ignored = ->(data = {}) { data[:ghost] }
    data.values_at('title', 'author')
  end
end
