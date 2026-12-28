class UnknownApp < Sinatra::Base
  register Sinatra::Namespace
  FROM_ENV = ENV.fetch('PREFIX', '/fromenv')
  CHOSEN = RUBY_VERSION > '3' ? '/new' : '/old'
  GROWN = +'/grown'
  GROWN << '/more'
  MAYBE = '/maybe'
  MAYBE = '/other' if RUBY_VERSION > '3'
  local = '/local'
  namespace(FROM_ENV) { get('/x') { 'ok' } }
  namespace(CHOSEN) { get('/x') { 'ok' } }
  namespace(GROWN) { get('/x') { 'ok' } }
  namespace(MAYBE) { get('/x') { 'ok' } }
  namespace(local) { get('/x') { 'ok' } }
  # Two files disagree on its value.
  namespace(Stores::SHARED) { get('/x') { 'ok' } }
  namespace("#{Paths::BASE}/#{Stores::SHARED}") { get('/partly') { 'ok' } }
end
