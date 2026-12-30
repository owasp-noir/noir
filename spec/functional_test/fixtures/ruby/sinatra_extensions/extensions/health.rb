module Extensions
  module Health
    def self.registered(app)
      app.get("/health") { "ok" }
    end
  end
end
