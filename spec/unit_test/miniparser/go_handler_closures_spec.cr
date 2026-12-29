require "spec"
require "../../../src/miniparsers/go_named_handler"

describe Noir::GoHandlerClosures do
  it "resolves a closure at each registration and restores outer bindings" do
    source = <<-GO
      package main
      func setup(r *gin.Engine) {
          h := func(c *gin.Context) { c.Query("first") }
          r.GET("/one", h)
          {
              var h = func(c *gin.Context) { c.Query("inner") }
              r.GET("/two", h)
          }
          r.GET("/three", h)
          h = func(c *gin.Context) { c.Query("next") }
          r.GET("/four", h)
          h = other
          r.GET("/five", h)
      }
      GO
    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    closures = Noir::GoHandlerClosures.new(source, routes).resolved
    named = Noir::GoNamedHandler.new(source, "main.go", routes, closures: closures)
    routes.map { |route| named.handler_for(route).try(&.line) }.should eq([3, 6, 3, 10, nil])
    routes.map { |route| named.registration_args(route).first }.should eq([
      %(func(c *gin.Context) { c.Query("first") }),
      %(func(c *gin.Context) { c.Query("inner") }),
      %(func(c *gin.Context) { c.Query("first") }),
      %(func(c *gin.Context) { c.Query("next") }),
      "h",
    ])
  end

  it "keeps straight-line reassignments through blocks and isolates nested functions" do
    source = <<-GO
      package main
      func setup(r *gin.Engine) {
          h := (func(c *gin.Context) { c.Query("first") })
          r.GET("/one", (h))
          {
              h = (func(c *gin.Context) { c.Query("next") })
              r.GET("/two", h)
          }
          _ = func() {
              h = func(c *gin.Context) { c.Query("other") }
          }
          r.GET("/three", h)
      }
      GO
    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    closures = Noir::GoHandlerClosures.new(source, routes).resolved
    named = Noir::GoNamedHandler.new(source, "main.go", routes, closures: closures)
    routes.map { |route| named.handler_for(route).try(&.line) }.should eq([3, 6, 6])
  end
end

describe "Middleware function values" do
  it "captures group and Use arguments before reassignment" do
    source = <<-GO
      package main
      func setup(app *fiber.App) {
        h := func(c fiber.Ctx) error { c.Query("first"); return nil }
        group := app.Group("/api", h)
        h = func(c fiber.Ctx) error { c.Query("second"); return nil }
        group.Use(h)
        h = unused
        group.Get("/items", list)
        app.Get("/outside", list)
      }
      GO
    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    index = Noir::TreeSitterGoRouteExtractor.middleware_index(source)
    closures = Noir::GoHandlerClosures.new(source, routes, index).resolved
    named = Noir::GoNamedHandler.new(source, "main.go", routes, middleware_index: index, closures: closures)
    routes.size.should eq(2)
    named.inline_middleware(routes.first).should eq([
      %(func(c fiber.Ctx) error { c.Query("first"); return nil }),
      %(func(c fiber.Ctx) error { c.Query("second"); return nil }),
    ])
    named.inline_middleware(routes.last).should be_nil
  end
end

describe "Fiber middleware prefixes" do
  it "keeps a prefix local even when two registrations share a line" do
    source = <<-GO
      package main
      import "github.com/gofiber/fiber/v3"
      func setup() {
        app := fiber.New()
        app.Use("/ws", func(c fiber.Ctx) error { c.Get("host"); return c.Next() })
        app.Get("/ws/chat", chat); app.Get("/outside", other)
      }
      GO
    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    index = Noir::TreeSitterGoRouteExtractor.middleware_index(source)
    named = Noir::GoNamedHandler.new(source, "main.go", routes, middleware_index: index)
    routes.size.should eq(2)
    named.inline_middleware(routes.first).try(&.size).should eq(1)
    named.inline_middleware(routes.last).should be_nil
  end

  it "matches a group-relative prefix against the full URL" do
    source = <<-GO
      package main
      import "github.com/gofiber/fiber/v3"
      func setup() {
        app := fiber.New()
        g := app.Group("/api")
        g.Use("/v1", func(c fiber.Ctx) error { c.Get("version"); return c.Next() })
        g.Get("/v1/items", list)
        g.Get("/v2/items", list)
      }
      GO
    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    index = Noir::TreeSitterGoRouteExtractor.middleware_index(source)
    named = Noir::GoNamedHandler.new(source, "main.go", routes, middleware_index: index)
    routes.size.should eq(2)
    named.inline_middleware(routes.first).try(&.size).should eq(1)
    named.inline_middleware(routes.last).should be_nil
  end
end
