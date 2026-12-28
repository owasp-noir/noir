# A `namespace` takes conditions, which add no prefix, where it takes a path.
# One variable name holds either, in both orders.
class HashFirstApp < Sinatra::Base
  register Sinatra::Namespace
  opts = { provides: :json }
  namespace(opts) { get('/hash-first') { 'ok' } }
  %w[/p /q].each { |opts| namespace(opts) { get('/block-path') { 'ok' } } }
  opts = '/late' if ENV['LATE']
  namespace(opts) { get('/maybe-path') { 'ok' } }
end

class PathSecondApp < Sinatra::Base
  register Sinatra::Namespace
  opts = '/two'
  namespace(opts) { get('/path-second') { 'ok' } }
end

class HashThirdApp < Sinatra::Base
  register Sinatra::Namespace
  opts = { provides: :json }
  namespace(opts) { get('/hash-third') { 'ok' } }
end

class ExpressionApp < SharedBase
  local = { provides: :json }.freeze
  namespace(Paths::JSON_ONLY.merge(host_name: 'x')) { get('/merge') { 'ok' } }
  namespace(Paths::JSON_ONLY.dup) { get('/dup') { 'ok' } }
  namespace(local) { get('/frozen') { 'ok' } }
  namespace({ provides: :json }.merge(host_name: 'x')) { get('/inline') { 'ok' } }
  namespace(Hash[provides: :json]) { get('/constructed') { 'ok' } }
  @cond = { provides: :json }
  namespace(@cond) { get('/instance') { 'ok' } }
  CONDITIONS = [{ provides: :json }]
  namespace(CONDITIONS[0]) { get('/element') { 'ok' } }
  namespace(CONDITIONS.first) { get('/first') { 'ok' } }
  # What a method returns is not told.
  namespace(shared_conditions) { get('/method') { 'ok' } }
  namespace(shared_path) { get('/method-path') { 'ok' } }
  [Paths::JSON_ONLY].each { |item| namespace(item) { get('/each') { 'ok' } } }
end
