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

describe "Go static mount arguments" do
  it "keeps each URL paired with its disk path even on the same line" do
    source = <<-GO
      package main
      func main() {
        a := e.Group("/first")
        b := e.Group("/second")
        a.Static("/doc", "left"); b.Static("/doc", "right")
      }
      GO
    static_routes(source).map { |r| {r.path, r.static_disk_path} }.should eq([
      {"/first/doc", "left"}, {"/second/doc", "right"},
    ])
  end

  it "keeps two distinct targets for a shared URL" do
    source = %(package main\nfunc main() { r.Static("/doc", "a"); r.Static("/doc", "b") })
    static_routes(source).map(&.static_disk_path).should eq(["a", "b"])
  end

  it "does not shift later strings into an unread prefix or disk slot" do
    source = <<-GO
      package main
      func main() {
        r.Static(dynamic(), "/wrong", "public")
        r.Static("/wrong", dynamic(), "public")
        r.Static("/wrong")
        r.Static("/wrong", "")
      }
      GO
    static_routes(source).should be_empty
  end

  it "skips known non-router values, request contexts and external URLs" do
    source = <<-GO
      package main
      func serve(c echo.Context) {
        c.File("/download", "public")
        client.File("/wrong", "public")
        srv.client.Static("/wrong", "public")
        r.Static("https://example.com", "public")
      }
      GO
    static_routes(source).should be_empty
  end

  it "reads positional arguments across comments and ignores trailing middleware" do
    source = <<-GO
      package main
      func main() {
        r.Static(/* path */ `/docs`, /* dir */ "public//docs", middleware, "other")
      }
      GO
    route = static_routes(source).first
    {route.path, route.static_disk_path}.should eq({"/docs", "public/docs"})
    route.handler.should be_empty
    route.handler_args.should be_empty
  end

  it "reads package constants and path.Join with the local value at the call" do
    source = <<-GO
      package main
      const root = "/docs"
      func main() {
        dir := "public"
        r.Static(root + "/v1", path.Join(dir, "./data"))
        dir = "archive"
        r.Static(root + "/v2", dir)
      }
      GO
    static_routes(source).map { |r| {r.path, r.static_disk_path} }.should eq([
      {"/docs/v1", "public/data"}, {"/docs/v2", "archive"},
    ])
  end

  it "distinguishes local shadows from parameters and other functions" do
    source = <<-GO
      package main
      const dir = "global"
      func one() { dir := "local"; r.Static("/one", dir) }
      func two() { r.Static("/two", dir) }
      func three(dir string) { r.Static("/three", dir) }
      GO
    static_routes(source).map { |r| {r.path, r.static_disk_path} }.should eq([
      {"/one", "local"}, {"/two", "global"},
    ])
  end

  it "ignores comments when pairing names, expressions and parentheses" do
    source = <<-GO
      package main
      func main() {
        url, /* target */ dir := "/doc", /* value */ "public"
        r.Static((/* url */ url), dir)
      }
      GO
    static_routes(source).map { |r| {r.path, r.static_disk_path} }.should eq([{"/doc", "public"}])
  end

  it "rejects an uncertain directory after a conditional write" do
    source = <<-GO
      package main
      func main() {
        dir := "public"
        if debug { dir = "debug" }
        r.Static("/doc", dir)
      }
      GO
    static_routes(source).should be_empty
  end

  it "keeps seeded package selectors and literal Echo joins" do
    source = %(package main\nfunc main() { g := e.Group("/user"); g.File(paths.Suffix, paths.Doc) })
    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source, static_methods: %w[File], literal_join: true,
      string_seed: {"paths.Suffix" => "s", "paths.Doc" => "a.txt"})
    routes.map { |r| {r.path, r.static_disk_path} }.should eq([{"/users", "a.txt"}])
  end

  it "refreshes a receiver after a write, shadow or block exit" do
    source = <<-GO
      package main
      func main() {
        g := e.Group("/x")
        g.Static("/one", "a")
        g.Static("/two", "b")
        {
          g := echo.New()
          g.Static("/root", "c")
        }
        g.Static("/three", "d")
        g = echo.New()
        g.Static("/four", "e")
      }
      GO
    static_routes(source).map(&.prefix_heuristic?).should eq([false, false, true, false, true])
  end

  it "leaves direct constructor mounts at the root" do
    source = %(package main\nfunc main() { echo.New().Static("/docs", "public") })
    static_routes(source).map(&.path).should eq(["/docs"])
  end

  it "rejects disk paths with a NUL before filesystem lookup" do
    source = %(package main\nfunc main() { r.Static("/docs", "public\\x00dir") })
    static_routes(source).should be_empty
  end

  it "inherits the expression list only inside a local const block" do
    source = <<-GO
      package main
      func main() {
        const (
          _, _ = "/docs", "public"
          url, dir
        )
        r.Static(url, dir)
        var (
          a = "public"
          b string
        )
        r.Static("/wrong", b)
      }
      GO
    static_routes(source).map { |r| {r.path, r.static_disk_path} }.should eq([{"/docs", "public"}])
  end
end
