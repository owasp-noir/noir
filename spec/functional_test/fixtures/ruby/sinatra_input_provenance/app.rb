require 'sinatra'
require 'json'
require 'sinatra/namespace'

get '/client-only'
def helper
  get('/helper-only') { 'not registered' }
end

self.namespace '/api' do
  get '/query' do
    fields = params
    fields[:page]
    params = {}
    params[:ghost]
    fields.key?(:sort)
    rows.each { |fields| fields[:local] }
    incoming = request
    incoming.env['HTTP_X_TRACE']
  end

  post '/body' do
    data = JSON.load(request.body)
    data.[](:title)
    data.slice(:author, :category)
    data, other = external
    data[:ghost]
  end

  post '/mixed' do
    params.fetch(:page)
    payload = JSON.parse(request.body.read)
    payload[:name]
    cookies.fetch(:sid)
  end

  post '/defaults' do
    fields = params
    fields ||= cookies[:unused]
    fields &&= JSON.parse(request().body.read)
    fields['title']
    request.cookies['token']
    self.params[:mode]
  end

  link('/related') { params[:target] }
  unlink('/related') { 'ok' }
  get('/callback', &method(:show))

  get '/shadowed' do |params, request|
    params&.[](:ghost)
    JSON.parse(request.body.read)[:ghost] if request
    cookies[:sid]
  end
end
