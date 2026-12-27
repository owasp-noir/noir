require "spec"
require "../../../src/miniparsers/go_route_extractor_ts"

private def expression_routes(body : String, imports = "")
  source = "package main\n#{imports}\nfunc routes() {\n#{body}\n}"
  Noir::TreeSitterGoRouteExtractor.extract_routes(source,
    handle_method: ["Handle", "Add"], handle_many_methods: ["Match", "HandleMany"],
    method_values: true, string_seed: {"paths.Users" => "/users"})
end

describe "Go route expression boundaries" do
  [
    {"cleans dot segments", %q(r.GET(path.Clean("/api/./users/../list/"), h)), ["GET /api/list"]},
    {"keeps root when cleaning excess parents", %q(r.GET(path.Clean("/../../"), h)), ["GET /"]},
    {"joins static segments", %q(r.GET(path.Join("/api", "v1", "users"), h)), ["GET /api/v1/users"]},
    {"requires every path segment", %q(r.GET(path.Join("/api", missing), h)), [] of String},
    {"trims a prefix once", %q(r.GET(strings.TrimPrefix("/v1/v1/items", "/v1"), h)), ["GET /v1/items"]},
    {"trims a suffix once", %q(r.GET(strings.TrimSuffix("/v1/x/x", "/x"), h)), ["GET /v1/x"]},
    {"leaves a nonmatching suffix intact", %q(r.GET(strings.TrimSuffix("/stable", "/x"), h)), ["GET /stable"]},
    {"trims whitespace around a route", %q(r.GET(strings.TrimSpace(" /health "), h)), ["GET /health"]},
    {"lowercases a static segment", %q(r.GET("/" + strings.ToLower("API"), h)), ["GET /api"]},
    {"uppercases a static segment", %q(r.GET("/" + strings.ToUpper("api"), h)), ["GET /API"]},
    {"joins a literal string slice", %q(r.GET(strings.Join([]string{"", "api", "items"}, "/"), h)), ["GET /api/items"]},
    {"joins static references", %q(base := "/api"; r.GET(strings.Join([]string{base, "items"}, "/"), h)), ["GET /api/items"]},
    {"retains empty join elements", %q(r.GET(strings.Join([]string{"/v1", ""}, "/"), h)), ["GET /v1/"]},
    {"rejects a dynamic join element", %q(r.GET(strings.Join([]string{"/api", unknown}, "/"), h)), [] of String},
    {"rejects indexed slice elements", %q(r.GET(strings.Join([]string{1: "/x"}, "/"), h)), [] of String},
    {"combines strings with Sprint", %q(r.GET(fmt.Sprint("/v", "1", "/items"), h)), ["GET /v1/items"]},
    {"rejects partial Sprint arguments", %q(r.GET(fmt.Sprint("/v", runtime), h)), [] of String},
    {"reads an indexed format", %q(r.GET(fmt.Sprintf("/%[2]s/%[1]s", "users", "v2"), h)), ["GET /v2/users"]},
    {"continues after an explicit index", %q(r.GET(fmt.Sprintf("/%[1]s/%s", "a", "b"), h)), ["GET /a/b"]},
    {"allows reuse of indexed arguments", %q(r.GET(fmt.Sprintf("/%[1]s/%[1]s", "v1"), h)), ["GET /v1/v1"]},
    {"rejects an extra unindexed argument", %q(r.GET(fmt.Sprintf("/%s", "a", "b"), h)), [] of String},
    {"rejects missing format arguments", %q(r.GET(fmt.Sprintf("/%s/%s", "a"), h)), [] of String},
    {"rejects index zero", %q(r.GET(fmt.Sprintf("/%[0]s", "a"), h)), [] of String},
    {"keeps escaped percent literals", %q(r.GET(fmt.Sprintf("/100%%/%s", "done"), h)), ["GET /100%/done"]},
    {"formats a zero padded version", %q(r.GET(fmt.Sprintf("/v%02d", 3), h)), ["GET /v03"]},
    {"reads a hexadecimal integer", %q(r.GET(fmt.Sprintf("/v%d", 0x10), h)), ["GET /v16"]},
    {"reads an octal integer", %q(r.GET(fmt.Sprintf("/v%d", 010), h)), ["GET /v8"]},
    {"removes integer separators", %q(r.GET(fmt.Sprintf("/v%d", 1_000), h)), ["GET /v1000"]},
    {"formats hexadecimal digits", %q(r.GET(fmt.Sprintf("/x%X", 255), h)), ["GET /xFF"]},
    {"does not format a string as a decimal", %q(r.GET(fmt.Sprintf("/v%d", "abc"), h)), [] of String},
    {"does not format an integer as a string", %q(r.GET(fmt.Sprintf("/v%s", 1), h)), [] of String},
    {"bounds format padding", %q(r.GET(fmt.Sprintf("/v%0999999999d", 1), h)), [] of String},
    {"keeps a static method path", %q(p := "/users"; r.Handle("PUT", p, h)), ["PUT /users"]},
    {"combines a path constant in Handle", %q(const root = "/v1"; r.Handle(http.MethodGet, root + "/users", h)), ["GET /v1/users"]},
    {"reads a grouped Add path", %q(g := r.Group("/v1"); g.Add("POST", path.Join("/", "new"), h)), ["POST /v1/new"]},
    {"expands Match on a path variable", %q(p := "/one"; r.Match([]string{"GET", "POST"}, p, h)), ["GET /one", "POST /one"]},
    {"reads a package path in Match", %q(r.Match([]string{http.MethodPut}, paths.Users, h)), ["PUT /users"]},
    {"resolves multiple verbs on a composed path", %q(r.HandleMany("GET POST", "/v1" + paths.Users, h)), ["GET /v1/users", "POST /v1/users"]},
    {"rejects late path literals in Handle", %q(r.Handle("GET", runtime, "/ghost", h)), [] of String},
    {"rejects late path literals in Match", %q(r.Match([]string{"GET"}, runtime, "/ghost", h)), [] of String},
    {"rejects a method registration without a handler", %q(r.Handle("POST", "/ghost")), [] of String},
    {"rejects a method list without a handler", %q(r.Match([]string{"GET"}, "/ghost")), [] of String},
    {"keeps a group assigned from a chain", %q(g := r.Group("/v1").Group("/users"); g.GET("/all", h)), ["GET /v1/users/all"]},
    {"stacks a chain onto a bound group", %q(v := r.Group("/v1"); g := v.Group("/users").Group("/self"); g.GET("/id", h)), ["GET /v1/users/self/id"]},
    {"keeps a middleware link in a group assignment", %q(g := r.Group("/v1").Use(auth).Group("/team"); g.GET("/all", h)), ["GET /v1/team/all"]},
    {"unwraps a group initializer", %q(g := (r.Group("/v1")); g.GET("/users", h)), ["GET /v1/users"]},
    {"unwraps a parenthesized route receiver", %q((r).GET("/users", h)), ["GET /users"]},
    {"retains a parenthesized group chain", %q((r.Group("/v1")).GET("/users", h)), ["GET /v1/users"]},
    {"keeps a comment before a group call", %q(g := /* route */ r.Group("/v1"); g.GET("/users", h)), ["GET /v1/users"]},
    {"keeps a readable empty inline group", %q(r.Group("").GET("/items", h)), ["GET /items"]},
    {"does not promote a middleware literal to a group prefix", %q(g := r.Group(runtime, "ghost"); g.GET("/items", h)), ["GET /items"]},
    {"does not use a comparison as a path", %q(r.GET("/a" == "/b", h)), [] of String},
    {"resolves a format inside a group", %q(g := r.Group(fmt.Sprintf("/v%02d", 1)); g.POST("/items", h)), ["POST /v01/items"]},
    {"resolves a joined path inside a group", %q(g := r.Group(strings.Join([]string{"/api", "v1"}, "/")); g.GET("/items", h)), ["GET /api/v1/items"]},
  ].each do |description, body, expected|
    it description do
      expression_routes(body).map { |route| "#{route.verb} #{route.path}" }.should eq(expected)
    end
  end
end

describe "Go route expression scope" do
  it "formats integer zero" do
    expression_routes(%q(r.GET(fmt.Sprintf("/v%02d", 0), h))).map(&.path).should eq(["/v00"])
  end

  it "rejects the original name of a renamed import" do
    expression_routes(%q(r.GET(path.Join("/v1", "items"), h)), %q(import p "path")).should be_empty
  end

  it "does not assume a local Sprintf is fmt.Sprintf" do
    expression_routes(%q(r.GET(Sprintf("/%s", "ghost"), h)), %q(func Sprintf(s, v string) string { return v })).should be_empty
  end

  it "preserves the handler qualifier across comments" do
    expression_routes(%q(r.GET("/users", api. /* users */ List))).first.handler_args.should eq(["api.List"])
  end

  it "follows an imported path alias" do
    expression_routes(%q(r.GET(p.Join("/v1", "items"), h)), %q(import p "path")).map(&.path).should eq(["/v1/items"])
  end

  it "follows an imported strings alias" do
    expression_routes(%q(r.GET(s.TrimSuffix("/api/", "/"), h)), %q(import s "strings")).map(&.path).should eq(["/api"])
  end

  it "rejects an unrelated path import" do
    expression_routes(%q(r.GET(path.Join("/v1", "items"), h)), %q(import path "example.com/other")).should be_empty
  end

  it "does not borrow a shadowed formatter" do
    expression_routes(%q(fmt := other; r.GET(fmt.Sprintf("/%s", "ghost"), h)), %q(import "fmt")).should be_empty
  end

  it "keeps an indexed unknown segment marked" do
    route = expression_routes(%q(r.GET(fmt.Sprintf("/%[2]s/%[1]s", name, "org"), h))).first
    route.path.should eq("/org/{name}")
    route.prefix_unresolved?.should be_true
  end

  it "does not mark a static format as unresolved" do
    expression_routes(%q(r.GET(fmt.Sprintf("/v%d", 2), h))).first.prefix_unresolved?.should be_false
  end

  it "resolves dependencies in a joined slice declared before its parts" do
    expression_routes(%q(r.GET(full, h)), %q(import "strings"; var full = strings.Join([]string{base, "items"}, "/"); const base = "/v1")).map(&.path).should eq(["/v1/items"])
  end

  it "preserves the selected handler when the path uses another package" do
    route = expression_routes(%q(r.Handle("PUT", paths.Users, api.Update))).first
    route.handler.should eq("api.Update")
    route.handler_args.should eq(["api.Update"])
  end

  it "keeps the middleware and handler order on Match" do
    routes = expression_routes(%q(r.Match([]string{"PUT", "POST"}, paths.Users, auth, api.Update)))
    routes.size.should eq(2)
    routes.each { |r| r.handler_args.should eq(["auth", "api.Update"]) }
  end

  it "resolves a mounted sub-app under a composed prefix" do
    source = %q(package p; import "path"; func setup() { app.Mount(path.Join("/api", "v2"), sub); sub.Get("/items", h) })
    Noir::TreeSitterGoRouteExtractor.extract_routes(source, mount_methods: ["Mount"]).map(&.path).should eq(["/api/v2/items"])
  end

  it "keeps a dynamic precision conversion unresolved" do
    route = expression_routes(%q(r.GET(fmt.Sprintf("/price/%.2f", amount), h))).first
    route.path.should eq("/price/{amount}")
    route.prefix_unresolved?.should be_true
  end

  it "keeps a formatted child under a Chi scope" do
    source = %q(package p; import "fmt"; func setup(r chi.Router) { r.Route("/v1", func(r chi.Router) { r.Get(fmt.Sprintf("/v%02d", 3), h) }) })
    Noir::TreeSitterGoRouteExtractor.extract_chi_routes(source).map(&.path).should eq(["/v1/v03"])
  end

  it "keeps net/http methods on formatted patterns" do
    source = %q(package p; import "net/http"; import "fmt"; func setup() { http.HandleFunc(fmt.Sprintf("POST /v%02d", 3), h) })
    Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source).map { |r| {r.verb, r.path} }.should eq([{"POST", "/v03"}])
  end
end
