require "spec"
require "../../../src/miniparsers/go_route_extractor_ts"

private def fiber_import : String
  "github.com/gofiber/fiber"
end

private def mounted_routes(files : Hash(String, String), mount_methods = %w[Mount Use]) : Array(String)
  mounts = Noir::TreeSitterGoRouteExtractor.sub_app_mounts(files, fiber_import, mount_methods)
  files.flat_map do |path, source|
    Noir::TreeSitterGoRouteExtractor.extract_routes(source, mount_methods: ["Mount"], mounted_apps: mounts[path]?)
      .map { |r| "#{r.verb} #{r.path}" }
  end.sort!
end

private def main_go(body : String) : String
  "package main\n\nimport \"github.com/gofiber/fiber/v3\"\n\n#{body}\n"
end

describe "Noir::TreeSitterGoRouteExtractor.sub_app_mounts" do
  it "prefixes a sub-app mounted with Use and nested mounts written in any order" do
    source = main_go(<<-GO)
      func main() {
        app := fiber.New()
        in := fiber.New()
        out := fiber.New()
        in.Get("/x", h)
        out.Use("/in", in)
        app.Use("/out", out)
      }
      GO
    mounted_routes({"main.go" => source}).should eq(["GET /out/in/x"])
  end

  it "binds a local by its declaration, not its name" do
    source = main_go(<<-GO)
      func a(app *fiber.App) { s := fiber.New(); s.Get("/a", h); app.Mount("/pa", s) }
      func b(app *fiber.App) { s := fiber.New(); s.Get("/b", h); app.Mount("/pb", s) }
      func main() { app := fiber.New(); a(app); b(app) }
      GO
    mounted_routes({"main.go" => source}).should eq(["GET /pa/a", "GET /pb/b"])
  end

  it "follows a factory and a package-level app declared in another file" do
    main = main_go(%(func main() { app := fiber.New(); app.Use("/f", NewF()); app.Use("/p", pkgApp) }))
    other = main_go(<<-GO)
      func NewF() *fiber.App { f := fiber.New(); f.Get("/x", h); return f }
      var pkgApp = fiber.New()
      func init() { pkgApp.Get("/y", h) }
      GO
    mounted_routes({"main.go" => main, "other.go" => other}).should eq(["GET /f/x", "GET /p/y"])
  end

  it "binds nothing for a middleware, a parameter or an app mounted at two prefixes" do
    source = main_go(<<-GO)
      func mw(c fiber.Ctx) error { return c.Next() }
      func at(app *fiber.App, sub *fiber.App) { app.Use("/param", sub) }
      func main() {
        app := fiber.New()
        app.Use("/guard", mw)
        app.Get("/beside", h)
        p := fiber.New()
        p.Get("/p", h)
        at(app, p)
        twice := fiber.New()
        twice.Get("/t", h)
        app.Use("/t1", twice)
        app.Use("/t2", twice)
      }
      GO
    Noir::TreeSitterGoRouteExtractor.sub_app_mounts({"main.go" => source}, fiber_import, %w[Mount Use]).should be_empty
  end
end

describe "Noir::TreeSitterGoRouteExtractor::Route#remounted" do
  it "replaces the prefix the route was placed under" do
    route = Noir::TreeSitterGoRouteExtractor::Route.new("s", "GET", "/pb/a", "/a", "h", 0, offset: 0)
    route.remounted("/pb", "/pa").try(&.path).should eq("/pa/a")
    route.remounted("", "/m").try(&.path).should eq("/m/pb/a")
    route.remounted("/other", "/pa").should be_nil
  end
end
