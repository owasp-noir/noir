class RouteApp < Sinatra::Base
  register Sinatra::Namespace
  HEALTH = '/healthz'
  get(HEALTH) { 'ok' }
  get("#{HEALTH}/deep") { 'ok' }
  get(HEALTH + '/plus') { 'ok' }
  route(:put, HEALTH) { 'ok' }
  namespace(Paths::BASE) { post(HEALTH) { 'ok' } }
  # Not a route: no value, or no block.
  get(ENV['HEALTH']) { 'ok' }
  delete HEALTH
end
