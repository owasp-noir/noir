require "sinatra/base"
require "sidekiq/web"

# Nothing in this file adds a route that can be told: each stays unreported.
module UnsureExt
  def self.registered(app)
    get("/bare") { "self is the module" }
    app.helpers { get("/helper") { "a helper" } }
    [client].each { |app| app.get("/shadowed") { "another object" } }
    app.define_singleton_method(:later) { app.get("/later") { "when called" } }
    routes(app)
  end

  def self.routes(app)
    app.get("/delegated") { "not a hook" }
  end
end

module ReboundExt
  def self.registered(app)
    app = client
    app.get("/rebound") { "another object" }
  end
end

module SidekiqExt
  def self.registered(app)
    app.get("/sidekiq") { "Rails mounts this" }
  end
end
Sidekiq::Web.register SidekiqExt

module AliasedExt
  def self.registered(app)
    app.get("/aliased") { "under another name" }
  end
end
Shortcut = AliasedExt

module LateExt
  def self.registered(app)
    app.get("/late") { "when a method runs" }
  end
end

module MetaExt
  def self.included(base)
    base.get("/meta") { "on the singleton class" }
  end
end

module BlockExt
  def self.registered(app)
    app.get("/block") { "on an app without a name" }
  end
end
Blocked = Sinatra.new { register BlockExt }

class UnsureApp < Sinatra::Base
  register UnsureExt, ReboundExt, Shortcut

  class << self
    include MetaExt
  end

  def self.enable_late
    register LateExt
  end
end

# Only the class that inherits from BaseApp is mapped, below `/heir`.
module BaseExt
  def self.registered(app)
    app.get("/base") { "served at /heir/base" }
  end
end

class BaseApp < Sinatra::Base
  register BaseExt
end

class HeirApp < BaseApp
  get("/child") { "child" }
end

# config.ru maps an instance of the class, which is not read as its prefix.
module WrappedExt
  def self.registered(app)
    app.get("/wrapped") { "served at /wrapped/wrapped" }
  end
end

class WrappedApp < Sinatra::Base
  register WrappedExt
end
