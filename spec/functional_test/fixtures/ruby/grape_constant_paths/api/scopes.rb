# One constant name per class: each keeps its own value.
class TwinOne < Grape::API
  PREFIX = 'twin-one'
  namespace(PREFIX) { get('a') { 1 } }
  namespace :lit do
    resource(PREFIX) { get('b') { 1 } }
  end
end

class TwinTwo < Grape::API
  PREFIX = 'twin-two'
  namespace(PREFIX) { get('a') { 1 } }
end

# SEG also exists in Shop and at top level (lib/paths.rb).
module Shop
  class Inner < Grape::API
    SEG = 'innerseg'
    namespace(SEG) { get('lex') { 1 } }
  end

  class Outer < Grape::API
    namespace(SEG) { get('lex') { 1 } }
    namespace(::SEG) { get('lexroot') { 1 } }
  end
end

class Shop::Compact < Grape::API
  namespace(SEG) { get('lexcompact') { 1 } }
end

class Child < SharedBase
  namespace(INHERITED) { get('child') { 1 } }
end

class Mixed < Grape::API
  include PathMixin
  namespace(MIXED) { get('mixin') { 1 } }
end

class Includer < Grape::API
  PREFIX = 'includer-seg'
  include Pingable
end

# A version set in the superclass wins over the one around the mount.
class VersionBase < Grape::API
  V = 'p1'
  version V, using: :path
end

class VersionChild < VersionBase
  get('ch') { 1 }
end

class VersionOuter < Grape::API
  V = 'o1'
  version V, using: :path
  mount VersionChild
end

# Two mounted classes of one name keep the version each is mounted under.
module Blue
  class Users < Grape::API
    get('blue-users') { 1 }
  end
end

module Green
  class Users < Grape::API
    get('green-users') { 1 }
  end
end

class TwinMounts < Grape::API
  VB = 'blue'
  VG = 'green'
  version(VB, using: :path) { mount Blue::Users }
  version(VG, using: :path) { mount Green::Users }
end
