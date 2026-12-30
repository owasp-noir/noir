require "sinatra/base"

module BuiltExt
  def self.registered(app)
    app.get("/built-login") { "served at /built/built-login" }
  end
end

class BuiltApp < Sinatra::Base
  register BuiltExt
end

module SelfExt
  def self.registered(app)
    app.get("/self-login") { "served at /self/self-login" }
  end
end

class SelfApp < Sinatra::Base
  register SelfExt
end

module RoutedExt
  def self.registered(app)
    app.get("/routed-login") { "served at /routed/routed-login" }
  end
end

class RoutedApp < Sinatra::Base
  register RoutedExt
end

ROUTER.mount "/routed", RoutedApp
