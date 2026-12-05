require "spec"
require "../../../src/miniparsers/go_route_extractor_ts"

private def static_routes(source)
  Noir::TreeSitterGoRouteExtractor.extract_routes(source, static_methods: %w[Static File], literal_join: true)
    .select { |r| {"STATIC", "FILE"}.includes?(r.verb) }
end

describe "Noir::TreeSitterGoRouteExtractor static_methods" do
  it "reads a mount with the prefix its receiver gives a verb" do
    source = <<-GO
      package main
      func main() {
        e := echo.New()
        g := e.Group("/api")
        g.Static("/docs", "public/docs")
        g.File("/openapi.json", "files/openapi.json")
        e.Group("/inline").File("/robots.txt", "files/r.txt")
        e.Static("/pub", "static/pub")
      }
      GO
    routes = static_routes(source)
    routes.map { |r| {r.verb, r.raw_path, r.path, r.prefix_heuristic?} }.should eq([
      {"STATIC", "/docs", "/api/docs", false},
      {"FILE", "/openapi.json", "/api/openapi.json", false},
      {"FILE", "/robots.txt", "/inline/robots.txt", false},
      {"STATIC", "/pub", "/pub", false},
    ])
  end

  it "reads no mount without static_methods" do
    source = <<-GO
      package main
      func main() {
        g := e.Group("/api")
        g.Static("/docs", "public/docs")
      }
      GO
    Noir::TreeSitterGoRouteExtractor.extract_routes(source).should be_empty
  end

  it "marks a mount whose receiver this function binds to something else" do
    source = <<-GO
      package main
      func newRouter() {
        r := echo.New()
        r.Static("/rootr", "static/pub")
      }
      func viaRoot(r *echo.Echo) {
        r.File("/p.json", "f.json")
      }
      func admin(e *echo.Echo) {
        r := e.Group("/admin")
        r.File("/a.json", "f.json")
      }
      GO
    routes = static_routes(source)
    routes.map { |r| {r.raw_path, r.path, r.prefix_heuristic?} }.should eq([
      {"/rootr", "/admin/rootr", true},
      {"/p.json", "/admin/p.json", true},
      {"/a.json", "/admin/a.json", false},
    ])
  end

  it "marks a package-level receiver unless every binding of it is that group" do
    source = <<-GO
      package main
      var e = echo.New()
      var pg *echo.Group
      var g *echo.Echo
      var api *echo.Group
      func main() {
        e.Static("/pub", "public")
        pg.File("/pkgfile.json", "f.json")
        g.Static("/static", "public")
        api.File("/apifile.json", "f.json")
      }
      func v1(x *echo.Echo) {
        e := x.Group("/v1")
        e.GET("/users", h)
      }
      func setup(x *echo.Echo) {
        pg = x.Group("/pkg")
        g = echo.New()
        api = x.Group("/apipkg")
      }
      func admin() {
        g := g.Group("/admin")
        g.GET("/stats", h)
      }
      func local(x *echo.Echo) {
        api := x.Group("/local")
        api.GET("/l", h)
      }
      GO
    routes = static_routes(source)
    routes.map { |r| {r.raw_path, r.prefix_heuristic?} }.should eq([
      {"/pub", true},
      {"/pkgfile.json", false},
      {"/static", true},
      {"/apifile.json", true},
    ])
    routes.find! { |r| r.raw_path == "/pkgfile.json" }.path.should eq("/pkg/pkgfile.json")
  end

  it "marks a package-level receiver another file of the package binds" do
    source = <<-GO
      package main
      var api *echo.Group
      func setup(e *echo.Echo) { api = e.Group("/pkg") }
      func use() { api.File("/f.json", "f.json") }
      GO
    other = "package main\nfunc reset(e *echo.Echo) { api = e.Group(\"/alt\") }\n"
    unrelated = "package main\nfunc reset(e *echo.Echo) { web := e.Group(\"/alt\"); _ = web }\n"
    [{[other], true}, {[unrelated], false}].each do |sources, marked|
      routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source, static_methods: %w[Static File],
        literal_join: true, package_sources: sources).select { |r| r.verb == "FILE" }
      routes.map { |r| {r.path, r.prefix_heuristic?} }.should eq([{"/pkg/f.json", marked}])
    end
  end

  it "reads a mount in a helper under the prefix it is handed" do
    source = <<-GO
      package main
      func mount(g *echo.Group) {
        g.Static("/d", "static/d")
      }
      GO
    routes = Noir::TreeSitterGoRouteExtractor.extract_routes_from_function(source, "mount", {"g" => "/t1"},
      literal_join: true, static_methods: %w[Static File])
    routes.map { |r| {r.verb, r.path} }.should eq([{"STATIC", "/t1/d"}])
  end
end
