require "sinatra/base"
require "sinatra/namespace"
require_relative "extensions/auth"
require_relative "extensions/health"

class AccountApp < Sinatra::Base
  register AuthExtension
  get("/profile") { "profile" }
end

# Another parameter name, no parentheses, a constant path, registered in a block.
module NamingExt
  STATUS = "/naming/status"

  class << self
    def registered base
      base.get STATUS do
        "status"
      end
      base.put "/naming/:key", provides: :html do |key|
        key
      end
    end
  end
end

class NamingApp < Sinatra::Base
  configure do
    register NamingExt
  end
end

# Two hooks with the same parameter name, and one that nothing registers.
module FirstExt
  def self.registered(app)
    app.get("/first") { "first" }
  end
end

module SecondExt
  def SecondExt.registered(app)
    app.post("/second") { "second" }
  end
end

module GhostExt
  def self.registered(app)
    app.get("/ghost") { "never registered" }
  end
end

class PairApp < Sinatra::Base
  register FirstExt, SecondExt
end

# One extension on two apps.
class LeftApp < Sinatra::Base
  register Extensions::Health
  get("/own") { "left" }
end

class RightApp < Sinatra::Base
end
RightApp.register Extensions::Health

# self is the app, or a namespace of it. `app` is the app itself in both.
module ScopedExt
  PREFIX = "/const"

  def self.registered(app)
    app.register Sinatra::Namespace
    app.namespace "/ns" do
      get("/list") { "list" }
      namespace("/deep") { delete("/:id") { params["id"] } }
      app.get("/unprefixed") { "app" }
    end
    app.namespace(PREFIX) { get("/item") { "item" } }
    app.class_eval { get("/evaled") { "evaled" } }
  end
end

class ScopedApp < Sinatra::Base
  register ScopedExt
end

# An extension that registers another one.
module InnerExt
  def self.registered(app)
    app.get("/inner") { "inner" }
  end
end

module OuterExt
  def self.registered(app)
    client = HttpClient.new
    client.get("/remote") { "not a route" }
    app.register InnerExt
    app.get("/outer") { app.get("/in-handler") { "not a route" } }
  end
end

class ChainApp < Sinatra::Base
  register OuterExt
end

# The form of the Sinatra guide, on the classic app and on a modular one.
module Sinatra
  module SessionAuth
    def self.registered(app)
      app.get("/session-info") { "session" }
    end
  end

  register SessionAuth
end

class SessionApp < Sinatra::Base
  register Sinatra::SessionAuth
end

# Two modules called Routes.
module Alpha
  module Routes
    def self.registered(app)
      app.get("/alpha-only") { "alpha" }
    end
  end

  class App < Sinatra::Base
    register Routes
  end
end

module Beta
  module Routes
    def self.registered(app)
      app.get("/beta-only") { "beta" }
    end
  end

  class App < Sinatra::Base
    register Routes
  end
end

# The hook that `include` runs.
module IncludedRoutes
  def self.included(base)
    base.get("/direct") { "direct" }
    base.class_eval do
      post("/evaled") { "evaled" }
    end
  end
end

class IncludedApp < Sinatra::Base
  include IncludedRoutes
end

# Registered in a namespace.
module NestedExt
  def self.registered(app)
    app.get("/item") { "item" }
  end
end

class NestedApp < Sinatra::Base
  register Sinatra::Namespace
  namespace("/v1") { register NestedExt }
end
