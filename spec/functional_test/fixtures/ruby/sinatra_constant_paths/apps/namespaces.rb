class NestedApp < Sinatra::Base
  register Sinatra::Namespace
  OUTER = '/outer'
  INNER = '/inner'

  namespace OUTER do
    get('/top') { 'ok' }
    namespace(INNER) { get('/leaf') { 'ok' } }
    namespace('/lit') { get('/leaf') { 'ok' } }
  end
  namespace('/lit') { namespace(INNER) { get('/leaf') { 'ok' } } }
  namespace(OUTER) { post('/again') { 'ok' } }
end

class ArgumentApp < Sinatra::Base
  register Sinatra::Namespace
  conditions = { provides: :json }

  namespace("#{Paths::BASE}/interp") { get('/a') { 'ok' } }
  namespace(Paths::BASE + '/concat') { get('/b') { 'ok' } }
  namespace(Paths::DERIVED) { get('/c') { 'ok' } }
  namespace(Paths::BASE, provides: :json) { get('/d') { 'ok' } }
  namespace(provides: :json) { get('/only-conditions') { 'ok' } }
  namespace(Paths::JSON_ONLY) { get('/constant-conditions') { 'ok' } }
  namespace(conditions) { get('/variable-conditions') { 'ok' } }
end

PREFIX = '/top-level'

class FirstApp < Sinatra::Base
  register Sinatra::Namespace
  PREFIX = '/first'
  namespace(PREFIX) { get('/x') { 'ok' } }
  namespace(::PREFIX) { get('/x') { 'ok' } }
end

class SecondApp < Sinatra::Base
  register Sinatra::Namespace
  PREFIX = '/second'
  namespace(PREFIX) { get('/x') { 'ok' } }
end

class ThirdApp < Sinatra::Base
  register Sinatra::Namespace
  namespace(PREFIX) { get('/third') { 'ok' } }
end

class InheritingApp < SharedBase
  include Mixin
  namespace(BASE_PREFIX) { get('/x') { 'ok' } }
  namespace(MIXIN_PREFIX) { get('/x') { 'ok' } }
end

# Sinatra joins the parts as text. What then has no leading slash, or has an
# empty segment, answers no request.
class JoinApp < Sinatra::Base
  register Sinatra::Namespace
  TAIL = 'tail'
  EMPTY = ''
  BARE = 'bare'
  SLASHED = '/slashed/'
  namespace('/head') { namespace(TAIL) { get('/t') { 'ok' } } }
  namespace(EMPTY) { get('/empty') { 'ok' } }
  namespace(BARE) { get('/never') { 'ok' } }
  namespace('barelit') { get('/never-literal') { 'ok' } }
  namespace(SLASHED) { get('/never-doubled') { 'ok' } }
  namespace('/slashed-literal/') { get('/never-doubled') { 'ok' } }
  namespace('/') { get('/never-doubled') { 'ok' } }
  namespace('/slashed-literal/') { get('/?') { 'ok' } }
end
