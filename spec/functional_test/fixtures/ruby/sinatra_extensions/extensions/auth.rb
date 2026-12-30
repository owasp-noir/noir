module AuthExtension
  def self.registered(app)
    app.get("/login") { "form" }
    app.post("/login") { params["user"] }
    app.delete("/logout/:token") { params["token"] }
  end
end
