require "sinatra/base"

module LoginExt
  def self.registered(app)
    app.get("/login") { "served at /api/login" }
  end
end

class LoginApp < Sinatra::Base
  register LoginExt
end

module StatusExt
  def self.registered(app)
    app.get("/status") { "status" }
  end
end

module ListedExt
  def self.registered(app)
    app.get("/listed") { "served at /api/listed" }
  end
end

class ListedApp < Sinatra::Base
  register ListedExt
end

MIDDLEWARE = [ListedApp]

class MainApp < Sinatra::Base
  use LoginApp
  MIDDLEWARE.each { |app| use app }
  register StatusExt
end

# The same below `/`.
module HealthExt
  def self.registered(app)
    app.get("/health") { "health" }
  end
end

class HealthApp < Sinatra::Base
  register HealthExt
end

class FrontApp < Sinatra::Base
  use HealthApp
end
