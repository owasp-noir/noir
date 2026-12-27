class Values < Grape::API
  RESOURCES = %w[alphas betas].freeze

  namespace(Names::ROOT) { get('frozen') { 1 } }
  namespace(Names::DERIVED) { get('d') { 1 } }
  namespace(Names::ALIASED) { get('aliased') { 1 } }
  namespace(Names::JOINED) { get('j') { 1 } }
  namespace(Names::Deep::SYM) { get('s') { 1 } }
  RESOURCES.each do |res|
    namespace(res) { get('looped') { 1 } }
    delete(res) { 1 }
  end
end

# No certain value: a placeholder, never a guess and never a dropped segment.
class Unknowns < Grape::API
  SWITCHED = 'one' if ENV['SWITCH']
  PARTLY = ['known', ENV['EXTRA']]

  namespace(Names::FROM_ENV) { get('dyn') { 1 } }
  namespace(SWITCHED) { get('cond') { 1 } }
  namespace(Tenant::SLUG) { get('conflict') { 1 } }
  namespace(SomeGem::Engine::BASE) { get('gem') { 1 } }
  namespace("#{Names::STATS}/#{Names::LOOP_A}") { get('part') { 1 } }
  PARTLY.each do |item|
    namespace(item) { get('partly') { 1 } }
  end
  SWAPPED = %w[a b]
  SWAPPED[0] = 'zz'
  SWAPPED.each do |entry|
    namespace(entry) { get('swapped') { 1 } }
  end
  SHARED = 'seg'
  same = SHARED
  same << 'x'
  namespace(SHARED) { get('shared') { 1 } }
  segment = compute
  namespace(segment) { get('local') { 1 } }
end

# nil is a known value, and it adds nothing.
class Nils < Grape::API
  NONE = nil
  prefix NONE
  get('nil-prefix') { 1 }
  namespace(NONE) { get('nil-space') { 1 } }
end

# A setting that may not run is no certain prefix: served at /maybe here.
class Conditional < Grape::API
  OPTIONAL = 'optional'
  prefix OPTIONAL if ENV['OPTIONAL']
  get('maybe') { 1 }
end

class Expressions < Grape::API
  LEFT = 'left'
  RIGHT = 'right'
  namespace(ENV['SIDE'] ? LEFT : RIGHT) { get('tern') { 1 } }
  namespace LEFT do
    name = 'loc'
    get(name) { 1 }
  end
end
