require "spec"
require "../../../src/miniparsers/java_vertx_scoped_routes_ts"

private def scoped(body : String, constants = {} of String => String, import_line = "import io.vertx.ext.web.Router;", elsewhere = false)
  source = "#{import_line}\nclass C {\n#{body}\n}\n"
  {source, Noir::JavaVertxScopedRoutes.extract(source, constants, elsewhere, &.includes?(".end("))}
end

private def routes(body : String, import_line = "import io.vertx.ext.web.Router;", elsewhere = false) : Array(String)
  scoped(body, import_line: import_line, elsewhere: elsewhere)[1].routes.map { |route| "#{route.method} #{route.path}" }
end

describe Noir::JavaVertxScopedRoutes do
  loop_body = %(for (String n : List.of("a", "b")) r.get("/" + n).handler(this::show);)

  it "reads a loop registration with its line and handler" do
    _, result = scoped("void m(Router r) {\n#{loop_body}\n}")
    result.routes.map { |route| {route.method, route.path, route.line, route.handler} }
      .should eq([{"GET", "/a", 4, "this::show"}, {"GET", "/b", 4, "this::show"}])
  end

  it "leaves a plain registration to the analyzer" do
    source, result = scoped(%(void m(Router r) { r.get("/x").handler(rc -> rc.end()); }))
    result.routes.should be_empty
    result.superseded.should be_empty
    result.source.should eq(source)
  end

  it "blanks a scoped name that a String constant shares, keeping offsets" do
    source, result = scoped(%(void m(Router r, String item) { r.get("/한글" + item); r.put(OTHER); }), {"item" => "x", "OTHER" => "y"})
    result.source.should eq(source.sub("+ item", "+ $$$$"))
  end

  it "does not blank a router argument that a String constant shares its name with" do
    body = %(void m(Router r) { Router admin = Router.router(vertx); r.mountSubRouter("/a", admin); r.route("/b/*").subRouter(admin); })
    source, result = scoped(body, {"admin" => "admin"})
    result.source.should eq(source)
    source, result = scoped(%(void m(Router r, String admin) { r.mountSubRouter("/" + admin, admin); }), {"admin" => "admin"})
    result.source.should eq(source.sub("+ admin", "+ $$$$$"))
  end

  it "needs a receiver declared as a Vert.x Router" do
    routes("void m(Map r) { #{loop_body} }").should be_empty
    routes("void m(Router r) { #{loop_body} }", "import io.vertx.core.Vertx;\nimport io.javalin.Router;").should be_empty
    routes("void m() { var r = Router.router(vertx); #{loop_body} }").should eq(["GET /a", "GET /b"])
    routes("void m(Router r) { #{loop_body} }", "import io.vertx.mutiny.ext.web.*;").should eq(["GET /a", "GET /b"])
  end

  it "supersedes the plain routes of a router mounted in a loop" do
    _, result = scoped(<<-JAVA)
      void m(Router root) {
        Router child = Router.router(vertx);
        child.get("/x").handler(rc -> rc.end());
        for (String p : List.of("a", "b")) root.route("/" + p + "/*").subRouter(child);
      }
      JAVA
    result.routes.map(&.path).should eq(["/a/x", "/b/x"])
    result.superseded.should eq(Set{ {"child", 5, "/x"}, {"child", 6, ""} })
  end

  it "places a router created in each iteration only when it is declared there" do
    body = %(child.get("/about-" + v).handler(this::show); root.mountSubRouter("/" + v, child);)
    each = %(for (String v : List.of("a", "b")) { %s #{body} })
    declared = each % "Router child = Router.router(vertx);"
    created = each % "child = Router.router(vertx);"
    routes("void m(Router root) { #{declared} }").should eq(["GET /a/about-a", "GET /b/about-b"])
    routes("void m(Router root) { Router child; #{created} }").should be_empty
    routes("Router child; void m(Router root) { #{created} }").should be_empty
    routes("Router child = Router.router(vertx); void m(Router root) { #{created} }").should be_empty
    routes(%(Router child; void m(Router root) { List.of("a", "b").forEach(v -> { child = Router.router(vertx); #{body} }); })).should be_empty
    routes("Router child; void m(Router root) { #{each % "renew();"} } void renew() { child = Router.router(vertx); }").should be_empty
    routes("Router child; void m(Router root) { #{created.gsub("child", "this.child")} }").should be_empty
  end

  it "reads `this.child` as the field, unless a local hides it" do
    field = %(Router child = Router.router(vertx);)
    body = %(this.child.get("/x").handler(this::show);\nfor (String v : List.of("a", "b")) root.mountSubRouter("/" + v, this.child);)
    routes("#{field} void m(Router root) { #{body} }").should eq(["GET /a/x", "GET /b/x"])
    routes("#{field} void m(Router root, Router child) { #{body} }").should be_empty
    scoped("Router child;\nvoid m(Router root) { child = Router.router(vertx);\n#{body} }")[1].hidden.should eq(Set{ {"child", 5} })
  end

  it "does not place the routes of a router a loop variable may name" do
    routes(<<-JAVA).should be_empty
      void m(Router root) {
        Router a = Router.router(vertx);
        for (String v : List.of("a", "b")) a.get("/" + v).handler(this::show);
        for (Router route : List.of(a)) root.mountSubRouter("/x", route);
        root.route("/y");
      }
      JAVA
  end

  it "shows the pattern of a loop mount whose child has no route here" do
    routes(%(void m(Router root, Router other) { for (String p : List.of("a")) root.route("/" + p + "/*").subRouter(other); }))
      .should eq(["ANY /a/*"])
  end

  it "composes nested mounts and leaves out an unknown one" do
    nested = <<-JAVA
      void m(Router root) {
        Router api = Router.router(vertx);
        Router r = Router.router(vertx);
        #{loop_body}
        api.mountSubRouter("/in", r);
        root.mountSubRouter(PREFIX, api);
      }
      JAVA
    routes(nested.sub("PREFIX", %("/api"))).should eq(["GET /api/in/a", "GET /api/in/b"])
    routes(nested).should be_empty
  end

  it "does not place the routes of a helper this file calls or refers to" do
    helper = %(void fill(Router r) { #{loop_body} })
    mount = %(Router c = Router.router(vertx); %s; root.mountSubRouter("/c", c);)
    routes("void m(Router root) { #{mount % "log(c)"} } #{helper}").should eq(["GET /a", "GET /b"])
    routes("void m(Router root) { #{mount % "fill(c)"} } #{helper}").should be_empty
    routes("void m(Router root) { #{mount % "Optional.of(c).ifPresent(this::fill)"} } #{helper}").should be_empty
  end

  it "hides the plain routes of a router whose loop mount is unknown" do
    child = %(Router child = Router.router(vertx);\nchild.get("/x").handler(rc -> rc.end());\n)
    hidden = ->(mount : String) { scoped("void m(Router root, String given) {\n#{child}#{mount}\n}")[1].hidden }
    hidden.call(%(for (String p : load()) root.mountSubRouter("/" + p, child);)).should eq(Set{ {"child", 5} })
    hidden.call(%(for (String p : List.of("a")) { if (p.isEmpty()) continue; root.mountSubRouter("/" + p, child); })).should eq(Set{ {"child", 5} })
    hidden.call(%(root.mountSubRouter(given, child);)).should be_empty
    hidden.call(%(for (String p : List.of("a")) root.mountSubRouter("/" + p, child);)).should be_empty
  end

  it "tells apart routers that share a name, and mounts under an unknown prefix" do
    made = "Router child = Router.router(vertx);\n"
    two = "void a(Router root) {\n#{made}child.get(\"/x\").handler(this::h);\n}\nvoid b(Router root) {\n#{made}child.get(\"/y\").handler(this::h);\nroot.mountSubRouter(\"/b\", child);\n}"
    _, result = scoped(two)
    result.strangers.size.should eq(1)
    result.displaced.should be_empty
    nested = "void m(Router root, List<String> many) {\n#{made}Router in = Router.router(vertx);\nin.get(\"/x\").handler(this::h);\nchild.mountSubRouter(\"/in\", in);\nfor (String given : many) root.mountSubRouter(\"/\" + given, child);\n}"
    scoped(nested)[1].displaced.map(&.[0]).should eq(["in"])
  end

  it "shows an unknown part of a mount path as a placeholder" do
    made = "Router child = Router.router(vertx);\n"
    templates = ->(mount : String) { scoped("void m(Router root, String given) {\n#{made}#{mount}\n}")[1].templates.map(&.[1]) }
    templates.call(%(root.route("/" + given + "/*").subRouter(child);)).should eq(["/{given}/*"])
    templates.call(%(root.mountSubRouter("/api/" + Paths.VERSION, child);)).should eq(["/api/{VERSION}"])
    templates.call(%(root.mountSubRouter("/api", child);)).should be_empty
    templates.call(%(for (String p : load()) root.mountSubRouter("/" + p, child);)).should be_empty
  end

  it "keeps the root routes of a loop-mounted router that also serves requests" do
    body = %(child.get("/x").handler(this::show); for (String p : %s) root.mountSubRouter("/" + p, child); server.requestHandler(child);)
    _, result = scoped("void m(Router root) { Router child = Router.router(vertx); #{body % %(List.of("a"))} }")
    result.routes.map(&.path).should eq(["/a/x"])
    result.superseded.should eq(Set{ {"child", 3, ""} })
    scoped("void m(Router root, Router child) { #{body % "load()"} }")[1].hidden.should be_empty
  end

  it "needs a router served in this file when another file mounts routers" do
    built = "Router m() { Router r = Router.router(vertx); #{loop_body} %s }"
    routes(built % "return r;").should eq(["GET /a", "GET /b"])
    routes(built % "return r;", elsewhere: true).should be_empty
    routes("void m(Router r) { #{loop_body} }", elsewhere: true).should be_empty
    routes("void m(@Observes Router r) { #{loop_body} }", elsewhere: true).should eq(["GET /a", "GET /b"])
    routes(built % "server.requestHandler(r).listen(1);", elsewhere: true).should eq(["GET /a", "GET /b"])
    routes(built % "server.requestHandler(req -> r.handle(req));", elsewhere: true).should eq(["GET /a", "GET /b"])
  end
end
