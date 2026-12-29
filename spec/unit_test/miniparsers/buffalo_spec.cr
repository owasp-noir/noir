require "spec"
require "../../../src/miniparsers/go_route_extractor_ts"
require "../../../src/miniparsers/go_route_extractor_ts/buffalo"

describe Noir::TreeSitterGoRouteExtractor do
  it "expands Buffalo ANY only on known applications and static groups" do
    source = <<-GO
      package actions
      import b "github.com/gobuffalo/buffalo"
      func routes(app *b.App) {
        app.Group("/v1").ANY("/ping", ping)
        app.Group(prefix).GET("/unknown", handler)
        client.GET("/other", handler)
        app = other
        app.GET("/shadow", handler)
      }
      GO
    routes = Noir::TreeSitterGoRouteExtractor.extract_buffalo_routes(source)
    routes.map(&.path).uniq!.should eq ["/v1/ping"]
    routes.map(&.method).sort!.should eq %w[DELETE GET HEAD OPTIONS PATCH POST PUT]
  end

  it "derives the resource parameter from the type and skips absent optional actions" do
    source = <<-GO
      package actions
      import "github.com/gobuffalo/buffalo"
      func routes(app *buffalo.App) {
        app.Resource("/people", &UsersResource{})
      }
      GO
    routes = Noir::TreeSitterGoRouteExtractor.extract_buffalo_routes(source)
    routes.map(&.path).tally.should eq({"/people" => 2, "/people/{user_id}" => 3})
  end
end
