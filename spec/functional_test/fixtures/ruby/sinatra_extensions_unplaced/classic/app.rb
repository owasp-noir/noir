require "sinatra/base"

# Registers itself on the classic app, which config.ru does not run.
module Sinatra
  module Guide
    def self.registered(app)
      app.get("/guide") { "served at /gem/guide and /new/guide" }
    end
  end

  register Guide
end

class GemApp < SomeGem::Base
  register Sinatra::Guide
end

NewApp = Sinatra.new do
  register Sinatra::Guide
end

class GuideApp < Sinatra::Base
  get("/own") { "own" }
end
