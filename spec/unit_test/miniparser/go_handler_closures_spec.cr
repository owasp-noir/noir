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
