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

  it "isolates resource methods across receivers and skips conflicting parameter keys" do
    source = <<-GO
      package actions
      import b "github.com/gobuffalo/buffalo"
      func routes(app *b.App) {
        app.Resource("/books", &BooksResource{})
        app.Resource("/items", &ItemsResource{})
        app.Resource("/more", &BooksResource{})
      }
      GO
    actions = <<-GO
      package actions
      const bookKey = "isbn"
      func (*BooksResource) ParamKey() string { return bookKey }
      func (BooksResource) Edit() {}
      func (ItemsResource) New() {}
      func (ItemsResource) ParamKey() string { return "sku" }
      GO
    variant = "package actions\nfunc (ItemsResource) ParamKey() string { return \"code\" }"
    routes = Noir::TreeSitterGoRouteExtractor.extract_buffalo_routes(source, [actions, variant])
    routes.select(&.method.==("GET")).map(&.path).should eq %w[/books /books/{isbn} /books/{isbn}/edit /items /items/new /more /more/{isbn} /more/{isbn}/edit]
  end
end
