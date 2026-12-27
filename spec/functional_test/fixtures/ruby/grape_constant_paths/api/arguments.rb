class Verbs < Grape::API
  LEAF = 'leaf'
  ID_KEY = :item_id
  LEAVES = %w[leaf-one leaf-two].freeze

  get(LEAF) { 1 }
  route(:put, Names::STATS) { 1 }
  get(['list-lit', Names::Deep::SYM]) { 1 }
  post(LEAVES) { 1 }
  get("tpl/#{Names::STATS}/#{LEAF}") { 1 }
  namespace("#{LEAF}-ns") { get('tpl') { 1 } }
  namespace :items do
    route_param(ID_KEY) { get('rp') { 1 } }
  end
  get requirements: Names::RULES do
    1
  end
end

class Versioned < Grape::API
  PFX = 'pfx'
  VER = 'v7'
  prefix PFX
  version VER, using: :path
  get('pv') { 1 }
  mount Nested => Names::MOUNT
end

class HeaderVersioned < Grape::API
  VER = 'v8'
  version VER, using: :header, vendor: 'acme'
  get('hv') { 1 }
end

class Nested < Grape::API
  get('m1') { 1 }
end

# `**OPTS` may hold any strategy, here one that adds no segment.
class SplatVersioned < Grape::API
  VER = 'v9'
  OPTS = { using: :header, vendor: 'acme' }.freeze
  version VER, **OPTS
  get('orders') { 1 }
end

# A setting holds for its block, or for the block it is called in.
class BlockVersioned < Grape::API
  V1 = 'v1'
  V2 = 'v2'
  PFX = 'inner'
  version V1, using: :path do
    get('users') { 1 }
  end
  version V2, using: :path do
    get('users') { 1 }
  end
  namespace :adm do
    prefix PFX
    version V1, using: :path
    get('in') { 1 }
  end
  get('health') { 1 }
end

class BlockMounts < Grape::API
  VA = 'va'
  VB = 'vb'
  version(VA, using: :path) { mount MountA }
  version(VB, using: :path) { mount MountB }
  mount MountC
end

# What a mounted class sets itself replaces what is set around its mount.
class OuterSettings < Grape::API
  PFX = 'outer'
  VER = 'v5'
  prefix PFX
  version VER, using: :path
  mount OwnPrefix
  mount OwnVersion
end

class OwnPrefix < Grape::API
  prefix :own
  get('op') { 1 }
end

class OwnVersion < Grape::API
  version 'v6', using: :path
  get('ov') { 1 }
end

class MountA < Grape::API
  get('ma') { 1 }
end

class MountB < Grape::API
  get('mb') { 1 }
end

class MountC < Grape::API
  get('mc') { 1 }
end

# The mirror: literal settings around a mounted class with its own constant.
class LiteralVersion < Grape::API
  version 'v1', using: :path
  mount ConstantVersion
end

class ConstantVersion < Grape::API
  V = 'v2'
  version V, using: :path
  get('x1') { 1 }
end

class LiteralPrefix < Grape::API
  prefix :api
  version 'v1', using: :path
  mount ConstantPrefix
end

class ConstantPrefix < Grape::API
  P = 'mp'
  prefix P
  mount PrefixLeaf
  get('mid') { 1 }
end

class PrefixLeaf < Grape::API
  get('leaf') { 1 }
end

# A namespace around a mount comes after the version.
class SpaceMount < Grape::API
  AREA = 'seg'
  namespace AREA do
    mount SpaceInner
  end
end

class SpaceInner < Grape::API
  get('i') { 1 }
end

class VersionSpaceMount < Grape::API
  V1 = 'v1'
  version V1, using: :path
  namespace(:q) { mount VersionSpaceInner }
end

class VersionSpaceInner < Grape::API
  get('x4') { 1 }
end
