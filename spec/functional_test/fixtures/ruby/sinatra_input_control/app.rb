require 'sinatra'
require 'json'

get '/search' do
  params['ghost'] if false
  fields = true ? params.to_h : cookies.to_h
  fields.fetch(*['page', '1'])
  fields.assoc(*['sort'])
  fields.values_at(*['q', *['tag']])
  fields.fetch('ghost', *['fallback', 'extra'])
  cookies.delete('sid')
  request.env.dup['HTTP_X_TRACE']
  while false
    headers['X-Ghost']
  end
end

post '/payload' do
  fields = JSON.parse(request.body.gets).freeze
  fields.fetch('name')
  fields.delete('token')
  begin
    query = params
  end while false
  query['mode']
end
