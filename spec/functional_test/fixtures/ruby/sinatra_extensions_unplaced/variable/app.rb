require "sinatra/base"

module LoopExt
  def self.registered(app)
    app.get("/loop") { "served at /looped/loop" }
  end
end

class LoopApp < Sinatra::Base
  register LoopExt
end

module LocalExt
  def self.registered(app)
    app.get("/local") { "served at /assigned/local" }
  end
end

class LocalApp < Sinatra::Base
  register LocalExt
end

module FirstExt
  def self.registered(app)
    app.get("/first") { "first" }
  end
end

class FirstApp < Sinatra::Base
  register FirstExt
end
