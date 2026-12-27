SEG = 'topseg'

module Names
  STATS = 'stats-seg'
  MOUNT = '/mounted/here'
  ROOT = 'root'.freeze
  DERIVED = "#{ROOT}/derived"
  ALIASED = ROOT
  JOINED = ROOT + '/joined'
  FROM_ENV = ENV.fetch('APP_PREFIX', 'env-default')
  LOOP_A = LOOP_B
  LOOP_B = LOOP_A

  module Deep
    SYM = :deepsym
  end
end

module PathMixin
  MIXED = 'mixed-in'
end

module Shop
  SEG = 'shopseg'
end

module Tenant
  SLUG = 'tenant-a'
end
