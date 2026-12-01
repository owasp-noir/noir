require 'sinatra'
require 'json'

# The issue's webhook: keys read off the parsed body.
post '/webhook' do
  data = JSON.parse(request.body.read)
  secret = data['secret']
  order_id = data['orderId']
end

# The body read into a variable first, parsed with symbol keys. Only the
# first level is a key; `params` is still a query read.
post '/orders' do
  request.body.rewind
  raw = request.body.read
  order = JSON.parse(raw, symbolize_names: true)
  halt 400 unless order[:amount]
  currency = order.fetch(:currency)
  city = order.dig(:shipping, :city)
  coupon = params[:coupon]
end

# Parsed and read in one expression.
put '/status' do
  JSON.parse(request.body.read)['state']
end

# `data` is not this route's body: the parse above belongs to another route.
patch '/profile' do
  data = load_profile
  data['ignored']
end

# Parsing something other than the request body.
post '/import' do
  settings = JSON.parse(File.read('settings.json'))
  settings['notABodyKey']
end
