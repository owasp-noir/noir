module Paths
  BASE = '/base'
  DERIVED = "#{BASE}/derived".freeze
  MAPPED = '/mapped'
  JSON_ONLY = { provides: :json }
end

module Mixin
  MIXIN_PREFIX = '/mixin'
end

class SharedBase < Sinatra::Base
  register Sinatra::Namespace
  BASE_PREFIX = '/superclass'

  def self.shared_conditions
    Paths::JSON_ONLY.dup
  end

  def self.shared_path = '/shared'
end
