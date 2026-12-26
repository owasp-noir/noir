require "spec"
require "../../../src/miniparsers/go_route_extractor_ts"
require "../../../src/miniparsers/go_request_param_extractor"

describe Noir::TreeSitterGoRouteExtractor do
  it "uses a cheap literal prefilter for net/http registrations" do
    Noir::TreeSitterGoRouteExtractor.net_http_route_source?("package main\n// HandleFunc is documented here").should be_true
    Noir::TreeSitterGoRouteExtractor.net_http_route_source?("package main\nfunc main() {}").should be_false
  end

  it "extracts every verb route in the Gin fixture with resolved group prefixes" do
    path = File.expand_path("../../../functional_test/fixtures/go/gin/server.go", __FILE__)
    source = File.read(path)

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)

    triples = routes.map { |r| {r.verb, r.path} }.sort!
    # Covers: direct verb calls on `r`, nested group chains
    # (users := r.Group("/group") → v1 := users.Group("/v1")),
    # and the `authorized := r.Group("/")` + path-without-slash case.
    triples.should eq([
      {"DELETE", "/mixed-delete"},
      {"GET", "/"},
      {"GET", "/admin"},
      {"GET", "/group/users"},
      {"GET", "/group/v1/migration"},
      {"GET", "/mixed-get"},
      {"GET", "/multiline"},
      {"GET", "/ping"},
      {"POST", "/admin"},
      {"POST", "/mixed-post"},
      {"POST", "/submit"},
      {"PUT", "/mixed-put"},
    ].sort)
  end

  it "handles multi-line verb calls that the legacy line-oriented extractor misses" do
    source = <<-GO
      package main
      func main() {
          r := gin.Default()
          r.GET(
              "/multi",
              handler,
          )
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/multi"}])
  end

  it "stacks nested groups correctly" do
    source = <<-GO
      package main
      func main() {
          r := chi.NewRouter()
          api := r.Group("/api")
          v1 := api.Group("/v1")
          users := v1.Group("/users")
          users.GET("/me", h)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map(&.path).should eq(["/api/v1/users/me"])
  end

  it "leaves unknown router variables untouched (no group prefix guess)" do
    source = <<-GO
      package main
      func main() {
          unknown.GET("/bare", h)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map { |r| {r.router_name, r.verb, r.path} }.should eq([{"unknown", "GET", "/bare"}])
  end

  it "ignores string literals that happen to look like paths in non-verb calls" do
    source = <<-GO
      package main
      func main() {
          c.Cookie("abcd_token")
          r.Something("/not-a-route", h)
          r.GET("/real", h)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map(&.path).should eq(["/real"])
  end

  it "rejects net/http client calls that share the GET/POST method names" do
    # Regression: `http.Get("http://localhost:8080/")` from
    # gin-gonic/examples/otel emitted a bogus `/http://localhost:8080/`
    # route. Real router paths are relative and never carry a scheme,
    # so reject absolute URLs to keep the net/http client API out.
    source = <<-GO
      package main
      func main() {
          r := gin.Default()
          r.GET("/legit", handler)
          http.Get("http://localhost:8080/")
          http.Post("https://example.com/api", "application/json", nil)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map(&.path).should eq(["/legit"])
  end

  it "rejects single-arg verb calls like gin.Context.Get value lookups" do
    # Regression: `c.Get("clientChan")` from
    # gin-gonic/examples/server-sent-event emitted a bogus `/clientChan`
    # route. Real route registrations always pass a handler argument
    # after the path; value-lookup helpers take a single string.
    source = <<-GO
      package main
      func handler(c *gin.Context) {
          v, ok := c.Get("clientChan")
          _ = v
          _ = ok
      }
      func main() {
          r := gin.Default()
          r.GET("/legit", handler)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map(&.path).should eq(["/legit"])
  end

  it "reads a struct-field receiver only when it is named Router or listed in router_fields" do
    source = <<-GO
      package main
      func (s *Server) routes(c *gin.Context) {
          s.router.GET("/lower", s.h)
          s.Router.GET("/upper", s.h)
          s.router.Group("/g").POST("/x", s.h)
          s.client.Get("/client", s.h)
          c.Request.Get("/request", s.h)
      }
      GO

    Noir::TreeSitterGoRouteExtractor.extract_routes(source).map(&.path).should eq(["/upper"])
    Noir::TreeSitterGoRouteExtractor.extract_routes(source, router_fields: Set{"router"}).map(&.path)
      .should eq(["/lower", "/upper", "/g/x"])
  end

  it "reads an accessor-call receiver only when router_fields lists it, with its prefix from the group map" do
    source = <<-GO
      package main
      func (s *Server) routes() {
          router.V1().POST("/login", login)
          router.Router().GET("/healthz", health)
          V1().GET("/local", h)
          s.Admin().Group("/users").GET("/:id", h)
          config.Get().Get("/config", h)
          router.V1("x").GET("/args", h)
      }
      GO

    Noir::TreeSitterGoRouteExtractor.extract_routes(source).should be_empty
    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source,
      {"router.V1()" => "/api/v1", "V1()" => "/api/v1", ".Admin()" => "/admin"},
      router_fields: Set{"router.V1()", "router.Router()", "V1()", ".Admin()"})
    routes.map(&.path).should eq(["/api/v1/login", "/healthz", "/api/v1/local", "/admin/users/:id"])
    routes.map(&.router_name).should eq(["router.V1()", "router.Router()", "V1()", ".Admin()"])
  end

  it "lists parameterless functions and methods with their declared result and returned name" do
    source = <<-GO
      package router
      func V1() *gin.RouterGroup { return v1 }
      func (s *Server) Admin() *gin.RouterGroup { return s.admin }
      func Maybe() *gin.Engine {
          if x { return nil }
          return router
      }
      func Group(p string) *gin.RouterGroup { return router.Group(p) }
      func Pair() (*gin.Engine, error) { return router, nil }
      GO

    Noir::TreeSitterGoRouteExtractor.router_accessors(source).map { |a| {a.name, a.method, a.result, a.returns} }.should eq([
      {"V1", false, "*gin.RouterGroup", "v1"},
      {"Admin", true, "*gin.RouterGroup", "s.admin"},
      {"Maybe", false, "*gin.Engine", nil},
    ])
  end

  it "resolves string constants and concatenations used as paths" do
    source = <<-GO
      package main
      const api = "/api"
      const users = "/users"

      func main() {
          r := gin.Default()
          group := r.Group(api)
          group.GET(users + "/:id", handler)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/api/users/:id"}])
  end

  it "keeps a dynamic Group prefix instead of dropping the chain" do
    # pagoda: `entities.Group(fmt.Sprintf("/%s", strings.ToLower(name)))`.
    # Treating the format as empty yielded `/add` and collapsed `GET ""`
    # onto `/`, so the admin group's middleware matched the public home.
    source = <<-GO
      package main
      import "fmt"
      func mount(e *echo.Echo, name string, id int, n interface{ GetName() string }) {
          e.GET("/", home)
          ag := e.Group("/admin", RequireAdmin)
          entities := ag.Group("/entity")
          ng := entities.Group(fmt.Sprintf("/%s", strings.ToLower(name)))
          ng.GET("", list)
          ng.GET("/add", add)
          ng.GET("/:id/edit", edit)
          entities.Group(fmt.Sprintf("/%s", n.GetName())).GET("/show", show)
          teams := e.Group(fmt.Sprintf("/teams/:%s", "team"))
          teams.GET("/list", h)
          pct := e.Group(fmt.Sprintf("/100%%/%s", name))
          pct.GET("/z", h)
          msg := fmt.Sprintf("title:%s", name)
          e.GET(msg, h)
          e.GET(fmt.Sprintf("/users/%d", id), h)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source, literal_join: true)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/"},
      {"GET", "/100%/{name}/z"},
      {"GET", "/admin/entity/{GetName}/show"},
      {"GET", "/admin/entity/{name}"},
      {"GET", "/admin/entity/{name}/:id/edit"},
      {"GET", "/admin/entity/{name}/add"},
      {"GET", "/teams/:team/list"},
      {"GET", "/users/{id}"},
    ])
  end

  it "leaves Group(s.base) and other non-literal prefixes unresolved" do
    # A config-driven base is not a format string. Inventing `/{base}`
    # would add a path param and change which slots
    # `GoEngine.drop_unslotted_path_params` can see.
    source = <<-GO
      package main
      func mount(e *echo.Echo, s *Server) {
          g := e.Group(s.base)
          g.GET("/list", h)
          v1 := e.Group(cfg.APIBase + "/v1")
          v1.GET("/users", h)
          called := e.Group(helper())
          called.GET("/k", h)
          e.GET("/health", h)
      }
      GO

    # The literal tail of `cfg.APIBase + "/v1"` is kept, as a route path's
    # is, and every route behind an unread prefix is marked (#3567).
    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path, r.prefix_unresolved?} }.sort_by!(&.[1]).should eq([
      {"GET", "/health", false},
      {"GET", "/k", true},
      {"GET", "/list", true},
      {"GET", "/v1/users", true},
    ])
  end

  it "keeps the literal tail of a route path behind a runtime base" do
    # oapi-codegen's chi server: `r.Get(options.BaseURL+"/status", ...)`
    # for every operation. Only an operand that is all runtime value is
    # dropped; a literal on either side of a gap is not a known path.
    source = <<-GO
      package api
      const apiPrefix = "/v1"
      func HandlerWithOptions(si ServerInterface, options ChiServerOptions, id string) http.Handler {
          r := chi.NewRouter()
          r.Group(func(r chi.Router) {
              r.Get(options.BaseURL+"/status", si.GetStatus)
          })
          r.Post(options.BaseURL+"/items", si.CreateItem)
          base := options.BaseURL
          r.Get(base+"/local", si.Local)
          r.Get(options.Host+options.BaseURL+"/two", si.Two)
          r.Get((options.BaseURL + "/paren"), si.Paren)
          r.Get(options.BaseURL+apiPrefix+"/mixed", si.Mixed)
          r.Get(apiPrefix+"/const", si.Const)
          r.MethodFunc("PATCH", options.BaseURL+"/mf", si.MF)
          r.Handle(options.BaseURL+"/handle", si.Handle)
          r.Get(options.BaseURL, si.Root)
          r.Get(options.BaseURL+id, si.All)
          r.Get(options.BaseURL+"rel", si.Rel)
          r.Get("/users/"+id, si.User)
          r.Get("/a/"+id+"/b", si.Gap)
          r.Get(options.BaseURL+"/x/"+id+"/y", si.Gap2)
          r.Get(apiPrefix+id+"/z", si.Gap3)
          r.Get(options.BaseURL+"/nohandler")
          c.httpClient.Post(c.baseURL+"/client", "application/json", body)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_chi_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"ANY", "/handle"},
      {"GET", "/local"},
      {"GET", "/paren"},
      {"GET", "/status"},
      {"GET", "/two"},
      {"GET", "/v1/const"},
      {"GET", "/v1/mixed"},
      {"PATCH", "/mf"},
      {"POST", "/items"},
    ])
    # Only the constant path was read in full (#3567).
    routes.reject(&.prefix_unresolved?).map(&.path).should eq(["/v1/const"])
    routes.find!(&.prefix_unresolved?).resolution.should eq({"prefix" => "unresolved"})
    routes.find! { |r| r.path == "/v1/const" }.resolution.should be_nil
  end

  it "marks a path read behind an unread base in every decoder that keeps one (#3567)" do
    verbs = <<-GO
      package main
      func routes(r *gin.Engine, base string) {
          v1 := r.Group("/v1")
          v1.GET(base+"/tail", h)
          v1.GET("/literal", h)
      }
      GO
    Noir::TreeSitterGoRouteExtractor.extract_routes(verbs).map { |r| {r.path, r.prefix_unresolved?} }
      .sort_by!(&.[0]).should eq([{"/v1/literal", false}, {"/v1/tail", true}])

    mux = <<-GO
      package main
      func routes(r *mux.Router, base string) {
          r.HandleFunc(base+"/hf", h).Methods("GET")
          r.Methods("POST").Path(base+"/path").HandlerFunc(h)
          r.HandleFunc("/plain", h).Methods("GET")
      }
      GO
    Noir::TreeSitterGoRouteExtractor.extract_routes(mux, handlefunc_methods: true).map { |r| {r.path, r.prefix_unresolved?} }
      .sort_by!(&.[0]).should eq([{"/hf", true}, {"/path", true}, {"/plain", false}])

    net_http = <<-GO
      package main
      import "net/http"
      func routes(base string) {
          mux := http.NewServeMux()
          v1 := http.NewServeMux()
          mux.Handle("/v1/", http.StripPrefix("/v1", v1))
          v1.HandleFunc(base+"/tail", h)
          http.HandleFunc("/plain", h)
      }
      GO
    Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(net_http).map { |r| {r.path, r.prefix_unresolved?} }
      .sort_by!(&.[0]).should eq([{"/plain", false}, {"/v1/tail", true}])

    beego = <<-GO
      package main
      func init() {
          web.Router(base+"/tail", &MainController{})
          web.Router("/plain", &MainController{})
      }
      GO
    Noir::TreeSitterGoRouteExtractor.extract_beego_routes(beego).map { |r| {r.path, r.prefix_unresolved?} }
      .sort_by!(&.[0]).should eq([{"/plain", false}, {"/tail", true}])

    gf = <<-GO
      package main
      func routes(s *ghttp.Server, base string) {
          s.BindHandler(base+"/tail", h)
          s.BindHandler("/plain", h)
      }
      GO
    Noir::TreeSitterGoRouteExtractor.extract_gf_routes(gf).map { |r| {r.path, r.prefix_unresolved?} }
      .sort_by!(&.[0]).should eq([{"/plain", false}, {"/tail", true}])
  end

  it "marks the routes of a group whose prefix was not read in full (#3567)" do
    source = <<-GO
      package main
      func routes(r *gin.Engine, cfg *Config, base string) {
          v1 := r.Group(base + "/v1")
          v1.GET("/tail", h)
          admin := v1.Group("/admin")
          admin.GET("/nested", h)
          seo := r.Group(cfg.BasePath)
          seo.GET("/robots.txt", h)
          named := r.Group(prefixFor("x"))
          named.GET("/call", h)
          lit := r.Group("/lit")
          lit.GET("/read", h)
          under := lit.Group(base + "/u")
          under.GET("/x", h)
          r.GET("/root", h)
      }
      GO
    Noir::TreeSitterGoRouteExtractor.extract_routes(source).map { |r| {r.path, r.prefix_unresolved?} }
      .sort_by!(&.[0]).should eq([
      {"/call", true},
      {"/lit/read", false},
      {"/lit/u/x", true},
      {"/robots.txt", true},
      {"/root", false},
      {"/v1/admin/nested", true},
      {"/v1/tail", true},
    ])
  end

  it "keeps safe tails and marks inline Group chains" do
    source = <<-GO
      package main
      func routes(r *gin.Engine, cfg Config, suffix string) {
          r.Group("/v0").GET("/ping", h)
          r.Group(cfg.Base + "/v1").GET("/status", h)
          r.Group(cfg.Base).GET("/root", h)
          r.Group(cfg.Base + "/v1").Group("/admin").GET("/users", h)
          r.Group(cfg.Base + "/v1" + suffix).GET("/gap", h)
          db.Group(cfg.Base + "/table").GET("/not-a-route", h)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map { |r| {r.path, r.prefix_unresolved?} }.sort_by!(&.[0]).should eq([
      {"/gap", true},
      {"/root", true},
      {"/v0/ping", false},
      {"/v1/admin/users", true},
      {"/v1/status", true},
    ])
  end

  it "keeps a group prefix's tail only where a route path's would be kept (#3567)" do
    # The tail rules of `route_path_text`: a name bound from a literal is
    # not a runtime base, and a gap between literals is not a tail.
    source = <<-GO
      package main
      func routes(r *gin.Engine, id string) {
          packageID := "/<id:(@" + RegexpNamePart + ")>"
          pkg := r.Group(packageID + "/<version>")
          pkg.GET("/info", h)
          gap := r.Group("/a/" + id + "/b")
          gap.GET("/c", h)
      }
      GO
    Noir::TreeSitterGoRouteExtractor.extract_routes(source).map { |r| {r.path, r.prefix_unresolved?} }
      .sort_by!(&.[0]).should eq([{"/c", true}, {"/info", true}])
  end

  it "leaves a group read elsewhere as it was read (#3567)" do
    # Two functions bind `g`: the flat map keeps the read prefix, as it did
    # before an unread one was recorded at all.
    source = <<-GO
      package main
      func a(r *gin.Engine) {
          g := r.Group("/a")
          g.GET("/x", h)
      }
      func b(r *gin.Engine, cfg *Config) {
          g := r.Group(cfg.Base)
          g.GET("/y", h)
      }
      GO
    Noir::TreeSitterGoRouteExtractor.extract_routes(source).map { |r| {r.path, r.prefix_unresolved?} }
      .sort_by!(&.[0]).should eq([{"/a/x", false}, {"/a/y", false}])
  end

  it "carries an unread group prefix to another file (#3567)" do
    groups = Noir::TreeSitterGoRouteExtractor.extract_groups(<<-GO)
      package main
      func setup(r *gin.Engine, cfg *Config) {
          api = r.Group(cfg.Base + "/api")
          plain = r.Group("/plain")
      }
      GO
    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(<<-GO, groups)
      package main
      func routes() {
          v2 := api.Group("/v2")
          v2.GET("/x", h)
          api.GET("/y", h)
          plain.GET("/z", h)
      }
      GO
    routes.map { |r| {r.path, r.prefix_unresolved?} }.sort_by!(&.[0])
      .should eq([{"/api/v2/x", true}, {"/api/y", true}, {"/plain/z", false}])
  end

  it "marks chi and mux routes under a scope whose prefix was not read in full (#3567)" do
    chi = <<-GO
      package main
      func routes(r chi.Router, base string) {
          r.Route(base+"/v1", func(r chi.Router) {
              r.Get("/x", h)
              r.Route("/inner", func(r chi.Router) { r.Get("/y", h) })
          })
          r.Route("/lit", func(r chi.Router) { r.Get("/z", h) })
          r.Group(func(r chi.Router) { r.Get("/g", h) })
      }
      GO
    Noir::TreeSitterGoRouteExtractor.extract_chi_routes(chi).map { |r| {r.path, r.prefix_unresolved?} }
      .sort_by!(&.[0]).should eq([{"/g", false}, {"/lit/z", false}, {"/v1/inner/y", true}, {"/v1/x", true}])

    mux = <<-GO
      package main
      func routes(r *mux.Router, cfg *Config) {
          api := r.PathPrefix(cfg.Base + "/api").Subrouter()
          api.HandleFunc("/x", h).Methods("GET")
          lit := r.PathPrefix("/lit").Subrouter()
          lit.HandleFunc("/y", h).Methods("GET")
      }
      GO
    Noir::TreeSitterGoRouteExtractor.extract_routes(mux, group_method: "Subrouter", handlefunc_methods: true)
      .map { |r| {r.path, r.prefix_unresolved?} }.sort_by!(&.[0]).should eq([{"/api/x", true}, {"/lit/y", false}])
  end

  it "uses exported string values seeded into chi route extraction" do
    source = <<-GO
      package main
      func routes(r chi.Router) {
          r.Route(scim.BasePath, func(r chi.Router) {
              r.Get("/ResourceTypes", h)
          })
          r.Get(scim.BasePath+"/Schemas", h)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_chi_routes(
      source,
      external_string_values: {"scim.BasePath" => "/scim/v2"}
    )
    routes.map(&.path).sort!.should eq(["/scim/v2/ResourceTypes", "/scim/v2/Schemas"])
    routes.each(&.prefix_unresolved?.should be_false)
    routes.each(&.resolution.should be_nil)
  end

  it "does not read a name bound to a path built here as a runtime base" do
    # gitea: `packageId` has a literal in it, so `/<version>` is not the
    # route; neither is `/x` for a name with two literal values.
    source = <<-GO
      package main
      func routes(r chi.Router, flag bool) {
          packageId := `/<id:(@` + npm.RegexpNamePart + `)>`
          r.Get(packageId+"/<version>", h)
          p := "/a"
          if flag {
              p = "/b"
          }
          r.Get(p+"/x", h)
          var tags = "/-/package" + packageId
          r.Put(tags+"/<tag>", h)
          base := os.Getenv("BASE_URL")
          r.Get(base+"/env", h)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_chi_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/env"}])
  end

  it "reads a two-argument client call with a runtime base as a route" do
    # A decision, not an accident: across 15 serve-and-call repos no
    # client call took this path, so no rule was added for it. The
    # Gin-style walker reads only receivers it saw built or passed as a
    # router. The chi walker reads any receiver whose field is not a
    # known non-router (`client`), so a client method with any second
    # argument reads as a route there, as its bare-literal form
    # (`s.api.Get("/health", &out)`) already does on main.
    source = <<-GO
      package main
      func (s *Service) Charge(payload *bytes.Reader, out *Health) {
          s.client.Post(s.cfg.UpstreamURL+"/v1/charge", payload)
          s.api.Get(s.endpoint+"/health", &out)
          s.upstream.Post(s.cfg.UpstreamURL+"/v1/refund", payload)
      }
      GO

    gin = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    gin.should be_empty
    chi = Noir::TreeSitterGoRouteExtractor.extract_chi_routes(source)
    chi.map { |r| {r.verb, r.path} }.sort!.should eq([{"GET", "/health"}, {"POST", "/v1/refund"}])
  end

  it "keeps the literal tail of a runtime base on Gin/Echo-style verbs too" do
    source = <<-GO
      package main
      func RegisterHandlersWithOptions(router gin.IRouter, si ServerInterface, options GinServerOptions) {
          router.GET(options.BaseURL+"/pets/:id", si.FindPetByID)
          router.GET(options.BaseURL, si.Root)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/pets/:id"}])
  end

  it "does not let a runtime base turn a stored constant into its tail" do
    # `B` is read before `A` is declared. Recording `/x` on the first pass
    # would make the second pass's `/api/x` disagree and drop `B`. `C` is
    # not stored as `/c`, and a name built from a literal is no runtime
    # base either, so `C+"/d"` is dropped rather than read as `/d`.
    source = <<-GO
      package main
      const B = A + "/x"
      const A = "/api"
      var C = cfg.Base + "/c"
      func main() {
          r := gin.Default()
          r.GET(B+"/y", h)
          r.GET(C+"/d", h)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/api/x/y"}])
  end

  it "extracts routes registered on inline group chains" do
    source = <<-GO
      package main

      func main() {
          r := gin.Default()
          r.Group("/api").GET("/users", handler)
          r.Group("/api").Group("/v1").POST("/teams", handler)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/api/users"},
      {"POST", "/api/v1/teams"},
    ])
  end

  it "detects root engine/router names from constructors and engine-typed params" do
    source = <<-GO
      package main

      func boot() {
          r := gin.New()
          e := echo.New()
          mux := chi.NewRouter()
          v1 := r.Group("/api/v1")
          v1.GET("/users", h)
      }

      func register(app *gin.Engine, grp *gin.RouterGroup) {
          grp.GET("/posts", h)
      }
      GO

    names = Noir::TreeSitterGoRouteExtractor.extract_engine_names(source)
    # Constructors (r/e/mux) and the *gin.Engine param (app) are roots;
    # `grp` is a *gin.RouterGroup (a real group param) and `v1` is a
    # derived group — neither is an engine.
    names.includes?("r").should be_true
    names.includes?("e").should be_true
    names.includes?("mux").should be_true
    names.includes?("app").should be_true
    names.includes?("grp").should be_false
    names.includes?("v1").should be_false
  end

  it "peels .Use(...) middleware chains before the verb call" do
    # Gin's `RouterGroup.Use(...)` / `Engine.Use(...)` return the
    # receiver, so `r.Use(mw).GET(...)` and
    # `r.Group("/x").Use(mw).POST(...)` are valid. The verb's operand is
    # the `.Use(...)` call; without peeling it the routes were dropped.
    source = <<-GO
      package main
      func main() {
          g := gin.New()
          g.Use(logMW).GET("/ping", pong)
          g.Group("/user").Use(authMW).POST("/", createUser)
          g.Group("/").Use(reqMW).POST("/message", createMsg)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/ping"},
      {"POST", "/message"},
      {"POST", "/user/"},
    ].sort)
  end

  it "collects group declarations whose RHS ends in a .Use(...) chain" do
    # `v1 := r.Group("/v1").Use(mw)` — the `.Use(...)` wraps the real
    # `.Group(...)` call. The group name must still bind to `/v1` so the
    # verb routes registered on `v1` later resolve with the prefix.
    source = <<-GO
      package main
      func main() {
          r := gin.Default()
          v1 := r.Group("/v1").Use(authMW)
          v1.GET("/users", listUsers)
          v2 := r.Group("/v2").Use(a).Use(b)
          v2.POST("/items", addItem)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/v1/users"},
      {"POST", "/v2/items"},
    ].sort)
  end

  it "peels PocketBase .Bind(...)/.Unbind(...) chains off a group declaration" do
    # `sub := rg.Group("/bars").Bind(mw).Unbind(id)` — PocketBase's
    # RouterGroup middleware binders return the group, so the prefix must
    # still resolve to `/bars` (otherwise the var falls back to a cross-file
    # binding of the same name and contaminates the routes).
    source = <<-GO
      package main
      func bind(rg *router.RouterGroup) {
          sub := rg.Group("/bars").Bind(requireAuth()).Unbind("rateLimit")
          sub.GET("", listBars)
          sub.DELETE("/{id}", deleteBar)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"DELETE", "/bars/{id}"},
      {"GET", "/bars"},
    ].sort)
  end

  it "collects group assignments from var declarations and later assignments" do
    source = <<-GO
      package main

      func main() {
          r := gin.Default()
          var api = r.Group("/api")
          var v1 *gin.RouterGroup
          v1 = api.Group("/v1")
          v1.GET("/users", handler)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/api/v1/users"}])
  end

  it "does not re-stack self-reassigned groups onto the file's own seeded prefix" do
    source = <<-GO
      package main

      func main() {
          app := fiber.New()
          var r fiber.Router = app
          r = r.Group("/a")
          r = r.Group("/b")
          r.Get("/x", handler)
      }
      GO

    # The engine seeds each file with the package map, which already holds
    # this file's own result for `r`.
    seed = Noir::TreeSitterGoRouteExtractor.extract_groups(source)
    seed["r"].should eq("/a/b")
    Noir::TreeSitterGoRouteExtractor.extract_groups(source, seed)["r"].should eq("/a/b")
    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source, seed)
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/a/b/x"}])
  end

  it "scopes a package-level func literal's params as locals, not its var block" do
    closure = <<-GO
      package main

      var setup = func(g *gin.RouterGroup) {
          g = g.Group("/v1")
          g.GET("/x", h)
      }
      GO
    Noir::TreeSitterGoRouteExtractor.extract_routes(closure, {"g" => "/api"})
      .map { |r| {r.verb, r.path} }.should eq([{"GET", "/v1/x"}])

    block = <<-GO
      package main

      var (
          g     *gin.RouterGroup
          setup = func() {
              g = g.Group("/v1")
              g.GET("/x", h)
          }
      )
      GO
    Noir::TreeSitterGoRouteExtractor.extract_routes(block, {"g" => "/api"})
      .map { |r| {r.verb, r.path} }.should eq([{"GET", "/api/v1/x"}])
  end

  it "stacks a package-level self-regroup onto the sibling file's binding" do
    source = <<-GO
      package main

      func setup() {
          r = r.Group("/v1")
          r.Get("/x", handler)
      }

      // A same-named param in another function doesn't make `r` local.
      func handler(w http.ResponseWriter, r *http.Request) {}
      GO

    # Not exported (it would feed back as this file's own seed) ...
    Noir::TreeSitterGoRouteExtractor.extract_groups(source).has_key?("r").should be_false
    Noir::TreeSitterGoRouteExtractor.extract_engine_names_and_groups(source)[1].has_key?("r").should be_false
    # ... but the sibling's `r = app.Group("/api")` seed is kept.
    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source, {"r" => "/api"})
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/api/v1/x"}])
  end

  it "reports group-binding candidates before cross-file prefixes resolve" do
    source = <<-GO
      package main

      func register(r *gin.Engine) {
          api := r.Group(configuredPrefix)
          v1 := api.Group("/v1")
          _ = v1
      }
      GO

    facts = Noir::TreeSitterGoRouteExtractor.extract_engine_names_and_groups(source)
    facts[2].should eq(Set{"api", "v1"})
    Noir::TreeSitterGoRouteExtractor.extract_engine_names_and_groups(source, track_group_candidates: false)[2].should be_nil
  end

  it "does not loop on reassigned string identifiers" do
    source = <<-GO
      package main

      func main() {
          r := gin.Default()
          path := "/first"
          path = "/second"
          r.GET(path, handler)
          r.GET("/legit", handler)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/legit"}])
  end

  it "extracts gorilla mux Handle routes and named tail chains" do
    source = <<-GO
      package main
      func main() {
          r := mux.NewRouter()
          r.Handle("/handler", http.HandlerFunc(handler)).Methods("POST").Name("handler.create")
          r.HandleFunc("/multi", handler).Methods("GET", "POST").Name("multi")
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source, handlefunc_methods: true)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/multi"},
      {"POST", "/handler"},
      {"POST", "/multi"},
    ].sort)
  end

  it "resolves http.MethodX constants in gorilla mux .Methods(...)" do
    # The idiomatic constant form (`.Methods(http.MethodPut)`) — used by
    # portainer and most net/http apps — was unresolved, so every such
    # route silently fell back to GET.
    source = <<-GO
      package main
      func main() {
          r := mux.NewRouter()
          r.Handle("/settings", h.update).Methods(http.MethodPut)
          r.Handle("/settings", h.inspect).Methods(http.MethodGet)
          r.HandleFunc("/items", h.list).Methods(http.MethodGet, http.MethodPost)
          r.HandleFunc("/items/{id}", h.del).Methods(http.MethodDelete)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source, handlefunc_methods: true)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"DELETE", "/items/{id}"},
      {"GET", "/items"},
      {"GET", "/settings"},
      {"POST", "/items"},
      {"PUT", "/settings"},
    ].sort)
  end

  it "extracts gorilla mux route builder chains" do
    source = <<-GO
      package main
      func main() {
          r := mux.NewRouter()
          r.Methods("GET").Path("/builder").HandlerFunc(handler)
          r.Path("/alternate").Methods("PATCH").Handler(http.HandlerFunc(handler))
          r.Methods("GET").Path("/filtered").Queries("type", "{type}", "page", "{page}").HandlerFunc(handler)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source, handlefunc_methods: true)
    routes.map { |r| {r.verb, r.path, r.query_params} }.sort_by! { |r| r[1] }.should eq([
      {"PATCH", "/alternate", [] of String},
      {"GET", "/builder", [] of String},
      {"GET", "/filtered", ["type", "page"]},
    ])
  end

  it "keeps the gorilla mux subrouter prefix through matcher and setter calls" do
    source = <<-GO
      package main
      func main() {
          r := mux.NewRouter()
          api := r.PathPrefix("/api").Subrouter().StrictSlash(true)
          api.HandleFunc("/a", h).Methods("GET")
          d := r.PathPrefix("/d").Methods("GET").Subrouter()
          d.HandleFunc("/e", h).Methods("GET")
          hp := r.Host("x.test").PathPrefix("/h").Subrouter()
          hp.HandleFunc("/f", h).Methods("GET")
          m := api.Methods("POST").Subrouter()
          m.HandleFunc("/g", h).Methods("POST")
          root := mux.NewRouter().PathPrefix("/root").Subrouter()
          root.HandleFunc("/i", h).Methods("GET")
          helper := newRouter().PathPrefix("/helper").Subrouter()
          helper.HandleFunc("/j", h).Methods("GET")
          nr := api.NewRoute().PathPrefix("/nr").Subrouter()
          nr.HandleFunc("/k", h).Methods("GET")
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source, group_method: "Subrouter", handlefunc_methods: true)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/api/a"},
      {"GET", "/d/e"},
      {"GET", "/api/nr/k"},
      {"GET", "/h/f"},
      {"GET", "/helper/j"},
      {"GET", "/root/i"},
      {"POST", "/api/g"},
    ].sort)
  end

  it "preserves wildcard methods for unconstrained gorilla mux routes" do
    source = <<-GO
      package main
      func main() {
          r := mux.NewRouter()
          r.HandleFunc("/all", handler)
          r.Path("/all-builder").HandlerFunc(handler)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source, handlefunc_methods: true)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"ANY", "/all"},
      {"ANY", "/all-builder"},
    ].sort)
  end

  it "does not mint phantom routes from verb-named value helpers" do
    # A cache's `Put`/`Get` and similar value helpers share a verb name
    # but take a context/receiver as their first argument, not a URL.
    # The path must be the FIRST positional argument of a verb call, so
    # these must produce no routes.
    source = <<-GO
      package main
      func main() {
          c.Put(context.Background(), "hello", "world", time.Minute)
          bm.Get(ctx, "name")
          store.Delete(ctx, "key")
          r.GET("/real", handler)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/real"}])
  end

  it "extracts beego controller routes with explicit method mappings" do
    source = <<-GO
      package main
      func main() {
          web.Router("/health", ctrl, "get:Health")
          web.Router("/update", ctrl, "post:Update")
          web.Router("/getOrPost", ctrl, "get,post:GetOrPost")
          web.Router("/multi", ctrl, "get:Read;delete:Remove")
          web.Router("/any", ctrl, "*:Any")
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_beego_routes(source)
    routes.map { |r| {r.verb, r.path, r.handler} }.sort!.should eq([
      {"ANY", "/any", "Any"},
      {"DELETE", "/multi", "Remove"},
      {"GET", "/getOrPost", "GetOrPost"},
      {"GET", "/health", "Health"},
      {"GET", "/multi", "Read"},
      {"POST", "/getOrPost", "GetOrPost"},
      {"POST", "/update", "Update"},
    ].sort)
  end

  it "resolves mapping-less beego controller routes from implemented methods" do
    source = <<-GO
      package main
      func main() {
          ctrl := &MainController{}
          web.Router("/", ctrl)
          web.Router("/inline", &OtherController{})
      }
      func (c *MainController) Get()  {}
      func (c *MainController) Post() {}
      func (c *MainController) Helper() {}
      func (c *OtherController) Delete() {}
      GO

    methods = Noir::TreeSitterGoRouteExtractor.extract_controller_methods(source)
    methods["MainController"].sort.should eq(["Get", "Post"])
    methods["OtherController"].should eq(["Delete"])

    routes = Noir::TreeSitterGoRouteExtractor.extract_beego_routes(source, methods)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"DELETE", "/inline"},
      {"GET", "/"},
      {"POST", "/"},
    ].sort)
  end

  it "falls back to GET for beego controllers it can't resolve" do
    source = <<-GO
      package main
      func main() {
          web.Router("/external", &controllers.UserController{})
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_beego_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/external"}])
  end

  it "does not fan out a cross-package controller using a same-named local type" do
    # A qualified `&controllers.UserController{}` is cross-package; even
    # though THIS package defines a `UserController` with Get+Post, the
    # qualified route must take the unresolved fallback (single GET), not
    # borrow the local type's methods.
    source = <<-GO
      package main
      func main() {
          web.Router("/local", &UserController{})
          web.Router("/external", &controllers.UserController{})
      }
      func (c *UserController) Get()  {}
      func (c *UserController) Post() {}
      GO

    methods = Noir::TreeSitterGoRouteExtractor.extract_controller_methods(source)
    routes = Noir::TreeSitterGoRouteExtractor.extract_beego_routes(source, methods)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/external"},
      {"GET", "/local"},
      {"POST", "/local"},
    ].sort)
  end

  it "ignores Router calls on non-beego operands" do
    source = <<-GO
      package main
      func main() {
          db.Router("/not-a-route", handler)
          web.Router("/yes", &C{})
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_beego_routes(source)
    routes.map(&.path).should eq(["/yes"])
  end

  it "drops gf value-getter `.Get(...)` and BindMiddleware/BindHookHandler" do
    # genv.Get / r.Get / gmeta.Get pass a bare key, never a `/`-path;
    # BindMiddleware/BindHookHandler attach to a pattern but aren't routes.
    source = <<-GO
      package main
      func main() {
          _ = genv.Get("GOPATH").String()
          _ = r.Get("authorization").String()
          _ = gmeta.Get(Req{}, "path").String()
          s.BindMiddleware("/*any", mw)
          s.BindHookHandler("/*any", hook, mw)
          s.BindHandler("/real", handler)
          s.GET("/verb", handler)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_gf_routes(source)
    routes.map(&.path).sort!.should eq(["/real", "/verb"])
  end

  it "extracts gf g.Meta standardized routes with method fan-out and params" do
    source = <<-GO
      package v1
      type GetUserReq struct {
          g.Meta `path:"/user/get" method:"get"`
          Id     int    `json:"id"`
      }
      type SaveReq struct {
          g.Meta `path:"/user/save" method:"put,patch"`
      }
      type ListReq struct {
          g.Meta `path:"/user/list"`
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_gf_meta_routes(source)
    pairs = routes.flat_map { |r| r.methods.map { |m| {m, r.path} } }.sort!
    pairs.should eq([
      # method-less -> "ALL" (analyzer fans this out to every verb)
      {"ALL", "/user/list"},
      {"GET", "/user/get"},
      {"PATCH", "/user/save"},
      {"PUT", "/user/save"},
    ].sort)
    routes.find! { |r| r.path == "/user/get" }.params.should eq(["id"])
  end

  it "extracts go-zero AddRoutes slice, AddRoute single, and group prefixes" do
    source = <<-GO
      package handler
      func RegisterHandlers(server *rest.Server) {
          server.AddRoutes(
              []rest.Route{
                  {Method: http.MethodPost, Path: "/user/login", Handler: h},
                  {Method: http.MethodGet, Path: "/user/info", Handler: h},
              },
              rest.WithPrefix("/v1"),
          )
          server.AddRoute(rest.Route{Method: http.MethodGet, Path: "/"})
          g := server.Group("/api/v1")
          g.AddRoute(rest.Route{Method: http.MethodDelete, Path: "/items/:id"})
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_gozero_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"DELETE", "/api/v1/items/:id"},
      {"GET", "/"},
      {"GET", "/v1/user/info"},
      {"POST", "/v1/user/login"},
    ].sort)
  end

  it "applies iris closure-group prefixes and method-first Handle/HandleMany" do
    source = <<-GO
      package main
      func main() {
          app := iris.New()
          app.Handle("GET", "/h", handler)
          app.HandleMany("GET POST", "/many", handler)
          app.PartyFunc("/pf", func(p iris.Party) {
              p.Get("/inside", handler)
              p.PartyFunc("/admin", func(a iris.Party) {
                  a.Get("/stats", handler)
              })
          })
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(
      source, group_method: "Party",
      handle_method: "Handle", handle_many_method: "HandleMany",
      closure_group_methods: ["Party", "PartyFunc"]
    )
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/h"},
      {"GET", "/many"},
      {"GET", "/pf/admin/stats"},
      {"GET", "/pf/inside"},
      {"POST", "/many"},
    ].sort)
  end

  it "extracts Echo QUERY routes, Add, and Match slice method routes" do
    source = <<-GO
      package main
      func main() {
          e := echo.New()
          e.QUERY("/search", handler)
          g := e.Group("/api")
          g.QUERY("/find", handler)
          e.Add("QUERY", "/add-query", handler)
          e.Match([]string{"GET", "QUERY"}, "/multi", handler)
          g.Match([]string{http.MethodGet, "QUERY"}, "/group-multi", handler)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(
      source,
      handle_method: "Add",
      handle_many_methods: ["Match"]
    )
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/api/group-multi"},
      {"GET", "/multi"},
      {"QUERY", "/add-query"},
      {"QUERY", "/api/find"},
      {"QUERY", "/api/group-multi"},
      {"QUERY", "/multi"},
      {"QUERY", "/search"},
    ].sort)
  end

  it "does not treat SQL-client Query calls as routes" do
    source = <<-GO
      package main
      func main() {
          e := echo.New()
          e.QUERY("/search", handler)
          session.Query("SELECT * FROM users WHERE id = ?", id)
          q.Query("UPDATE users SET name = ? WHERE id = ?", name, id)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([{"QUERY", "/search"}])
  end

  it "does not treat zap.Any logging field constructors as routes" do
    source = <<-GO
      package main
      func main() {
          r := gin.Default()
          r.GET("/ok", handler)
          global.GVA_LOG.Info("msg", zap.Any("error", err))
          slog.Any("mode", val)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/ok"}])
  end

  it "decodes chi MethodFunc/HandleFunc/Handle net-http registrations" do
    source = <<-GO
      package main
      func main() {
          r := chi.NewRouter()
          r.Route("/api", func(r chi.Router) {
              r.MethodFunc("GET", "/health", health)
              r.HandleFunc("/everything", everything)
          })
          r.Handle("/metrics", promhttp.Handler())
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_chi_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"ANY", "/api/everything"},
      {"ANY", "/metrics"},
      {"GET", "/api/health"},
    ].sort)
  end

  it "decodes chi Method(...) and http.MethodX constants as the verb" do
    source = <<-GO
      package main
      func main() {
          r := chi.NewRouter()
          r.Method("PATCH", "/meth", http.HandlerFunc(h))
          r.Method(http.MethodPut, "/put", http.HandlerFunc(h))
          r.MethodFunc(http.MethodDelete, "/mf", h)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_chi_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"DELETE", "/mf"},
      {"PATCH", "/meth"},
      {"PUT", "/put"},
    ])
  end

  it "does not read stdlib net/http Handle/HandleFunc as chi routes" do
    source = <<-GO
      package main
      func main() {
          r := chi.NewRouter()
          r.Get("/", index)
          http.HandleFunc("/legacy", legacy)
          http.Handle("/metrics", promhttp.Handler())
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_chi_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/"}])
  end

  it "skips only the receiver-matched mounted method body, not a same-named method" do
    # `subResource.Routes()` is the mount target; `server.Routes()` is a
    # top-level builder used directly and must keep its routes.
    source = <<-GO
      package main
      func (s server) Routes() chi.Router {
          r := chi.NewRouter()
          r.Get("/health", s.Health)
          return r
      }
      func (s subResource) Routes() chi.Router {
          r := chi.NewRouter()
          r.Get("/item", s.Item)
          return r
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_chi_routes(source, Set{"subResource.Routes"})
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/health"}])
  end

  it "detects gin router-builder helpers and grafts call-site prefixes" do
    source = <<-GO
      package routes
      func getRoutes() {
          v1 := router.Group("/v1")
          addUserRoutes(v1)
          addPingRoutes(v1)
          v2 := router.Group("/v2")
          addPingRoutes(v2)
      }
      func addUserRoutes(rg *gin.RouterGroup) {
          users := rg.Group("/users")
          users.GET("/", h)
      }
      func addPingRoutes(rg *gin.RouterGroup) {
          rg.GET("/ping", h)
      }
      GO

    builders = Noir::TreeSitterGoRouteExtractor.collect_router_group_builders(source)
    ks = builders.keys.to_a
    ks.sort!
    ks.should eq(["addPingRoutes", "addUserRoutes"])
    builders["addUserRoutes"].param.should eq("rg")

    calls = Noir::TreeSitterGoRouteExtractor.collect_router_builder_callsites(source, builders.keys.to_set)
    calls.map(&.[0..2]).sort!.should eq([{"addPingRoutes", "v1", ""}, {"addPingRoutes", "v2", ""}, {"addUserRoutes", "v1", ""}])

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes_from_function(source, "addUserRoutes", {"rg" => "/v1"})
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/v1/users/"}])

    ping_v2 = Noir::TreeSitterGoRouteExtractor.extract_routes_from_function(source, "addPingRoutes", {"rg" => "/v2"})
    ping_v2.map { |r| {r.verb, r.path} }.should eq([{"GET", "/v2/ping"}])
  end

  it "joins a group prefix and a relative path as written when asked (Echo)" do
    source = <<-GO
      package main
      func main() {
          e := echo.New()
          u := e.Group("/api/v1/user")
          u.GET("s", h)
          u.GET("", h)
          u.GET("/settings", h)
          root := e.Group("/admin/")
          root.GET("stats", h)
          e.GET("health", h)
      }
      GO

    echo = Noir::TreeSitterGoRouteExtractor.extract_routes(source, literal_join: true)
    echo.map(&.path).sort!.should eq ["/admin/stats", "/api/v1/user", "/api/v1/user/settings", "/api/v1/users", "health"]
    # Every other router joins with a `/`.
    joined = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    joined.map(&.path).sort!.should eq ["/admin/stats", "/api/v1/user", "/api/v1/user/s", "/api/v1/user/settings", "health"]
  end

  it "collects inline Group call-site as direct prefix for router builders" do
    source = <<-GO
      package routes
      func getRoutes() {
          addUserRoutes(router.Group("/v1"))
      }
      func addUserRoutes(rg *gin.RouterGroup) {
          rg.GET("/u", h)
      }
      GO

    builders = Noir::TreeSitterGoRouteExtractor.collect_router_group_builders(source)
    calls = Noir::TreeSitterGoRouteExtractor.collect_router_builder_callsites(source, builders.keys.to_set)
    calls.map(&.[0..2]).should eq([{"addUserRoutes", "/v1", ""}])
  end

  it "keeps unread inline Group tails at router-builder call sites" do
    source = <<-GO
      package routes
      func main(r *gin.Engine, cfg Config) {
          addUserRoutes(r.Group(cfg.Base + "/v2"))
          addUserRoutes(r.Group(cfg.Base))
          addUserRoutes(r.Group("/v0"))
      }
      func addUserRoutes(rg *gin.RouterGroup) {
          rg.GET("/users", h)
      }
      GO

    builders = Noir::TreeSitterGoRouteExtractor.collect_router_group_builders(source)
    calls = Noir::TreeSitterGoRouteExtractor.collect_router_builder_callsites(source, builders.keys.to_set)
    calls.map(&.[0..2]).sort!.should eq([
      {"addUserRoutes", "#{Noir::TreeSitterGoRouteExtractor::UNREAD_PREFIX}/v2", ""},
      {"addUserRoutes", Noir::TreeSitterGoRouteExtractor::UNREAD_PREFIX.to_s, ""},
      {"addUserRoutes", "/v0", ""},
    ].sort!)

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes_from_function(source, "addUserRoutes", {
      "rg" => "#{Noir::TreeSitterGoRouteExtractor::UNREAD_PREFIX}/v2",
    })
    routes.map { |r| {r.path, r.prefix_unresolved?} }.should eq([{"/v2/users", true}])

    unread = Noir::TreeSitterGoRouteExtractor::UNREAD_PREFIX.to_s
    bare = Noir::TreeSitterGoRouteExtractor.extract_routes_from_function(source, "addUserRoutes", {"rg" => unread})
    bare.map { |r| {r.path, r.prefix_unresolved?} }.should eq([{"/users", true}])

    literal = Noir::TreeSitterGoRouteExtractor.extract_routes_from_function(source, "addUserRoutes", {"rg" => "/v0"})
    literal.map { |r| {r.path, r.prefix_unresolved?} }.should eq([{"/v0/users", false}])
  end

  it "composes an inline sub-group call-site with its receiver's prefix" do
    source = <<-GO
      package main
      func main() {
          routes.AddPosts(api.Group("/posts"))
      }
      GO

    calls = Noir::TreeSitterGoRouteExtractor.collect_router_builder_callsites(source, Set{"AddPosts"}, {"api" => "/api/v1"})
    calls.map(&.[0..2]).should eq([{"AddPosts", "/api/v1/posts", "routes"}])
  end

  it "reads the group a router-wrapper literal is built from, and nothing else" do
    source = <<-GO
      package svr
      func Create(app *fiber.App, api fiber.Router) {
          admin := app.Group("/api/admin", func(c *fiber.Ctx) error { return c.Next() })
          ops := admin.Group("/ops")
          partner := api.Group("/partner")
          _ = &Admin{Router: admin}
          _ = Ops{ops}
          _ = &Partner{Router: partner}
          _ = &Admin{Router: app}
          _ = new(Admin)
      }
      var global = &Admin{Router: nil}
      GO
    types = {"Admin" => true, "Ops" => true, "Partner" => true}
    built = Noir::TreeSitterGoRouteExtractor.collect_router_wrapper_constructions(source, types, "Router")
    built.map { |c| {c.type_name, c.prefix} }.sort_by!(&.to_s).should eq([
      {"Admin", "/api/admin"}, {"Admin", nil}, {"Admin", nil}, {"Admin", nil},
      {"Ops", "/api/admin/ops"}, {"Partner", nil},
    ].sort_by!(&.to_s))
  end

  it "does not read a wrapper's group from a variable bound twice in its function" do
    source = <<-GO
      package svr
      func Create(app *fiber.App) {
          admin := app.Group("/a")
          w := &Admin{Router: admin}
          admin = app.Group("/b")
          var meta, other = app.Group("/m"), app.Group("/o")
          meta = nil
          _ = &Meta{Router: meta}
          for i, ops := range list {
              _ = i
          }
          ops := app.Group("/ops")
          _ = &Ops{Router: ops}
          v2 := app.Group("/v2")
          _ = &V2{Router: v2}
          _, _ = w, other
      }
      GO
    types = {"Admin" => true, "Meta" => true, "Ops" => true, "V2" => true}
    built = Noir::TreeSitterGoRouteExtractor.collect_router_wrapper_constructions(source, types, "Router")
    built.to_h { |c| {c.type_name, c.prefix} }.should eq({"Admin" => nil, "Meta" => nil, "Ops" => nil, "V2" => "/v2"})
  end

  it "binds a router-builder parameter by its exact qualified type when asked" do
    source = <<-GO
      package meta
      func RegisterAdmin(admin *svr.Admin, c Admin) { admin.Get("/x", h) }
      func RegisterOther(a *service.Admin) { a.Get("/y", h) }
      GO
    builders = Noir::TreeSitterGoRouteExtractor.collect_router_group_builders(source, "Admin", "svr")
    builders.keys.should eq(["RegisterAdmin"])
    builders["RegisterAdmin"].param.should eq("admin")
  end

  it "composes path-scoped Group closures that reuse the outer router (gitea web wrapper)" do
    # Chi's own `Group` takes no path, but gitea's `code.gitea.io/gitea/
    # modules/web` wrapper exposes `m.Group("/path", func(){...})` where the
    # closure has NO router parameter and reuses the captured `m`. The
    # prefix must still compose, recursively, onto the nested verb routes.
    source = <<-GO
      package routes
      func RegisterRoutes(m *web.Router) {
          m.Get("/", home)
          m.Group("/{username}/{reponame}", func() {
              m.Get("/issues", issues)
              m.Group("/settings", func() {
                  m.Get("/hooks", hooks)
                  m.Post("/hooks/gitea/new", newHook)
              })
          })
          m.Group(func() {
              m.Get("/healthz", healthz)
          })
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_chi_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/"},
      {"GET", "/healthz"},
      {"GET", "/{username}/{reponame}/issues"},
      {"GET", "/{username}/{reponame}/settings/hooks"},
      {"POST", "/{username}/{reponame}/settings/hooks/gitea/new"},
    ].sort)
  end

  it "extracts go-restful WebService routes with Path prefix and declared params" do
    source = <<-GO
      package main
      func register() {
          ws := new(restful.WebService)
          ws.Path("/users").Consumes(restful.MIME_JSON).Produces(restful.MIME_JSON)
          ws.Route(ws.GET("/{user-id}").To(u.findUser).
              Param(ws.PathParameter("user-id", "identifier of the user").DataType("integer")).
              Param(ws.QueryParameter("verbose", "verbose output")).
              Writes(User{}))
          ws.Route(ws.POST("").To(u.createUser).Reads(User{}))
          ws.Route(ws.DELETE("/{user-id}").To(u.removeUser).
              Param(ws.PathParameter("user-id", "identifier of the user")))
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_go_restful_routes(source)
    routes.map { |r| {r.verb, r.path, r.params} }.sort_by!(&.[1]).should eq([
      {"POST", "/users", [{"body", "json"}]},
      {"GET", "/users/{user-id}", [{"user-id", "path"}, {"verbose", "query"}]},
      {"DELETE", "/users/{user-id}", [{"user-id", "path"}]},
    ].sort_by!(&.[1]))
  end

  it "resolves go-restful prefixes per WebService variable" do
    source = <<-GO
      package main
      func register() {
          ws1 := new(restful.WebService)
          ws1.Path("/api/v1")
          ws1.Route(ws1.GET("/ping").To(ping))

          ws2 := new(restful.WebService)
          ws2.Path("/api/v2")
          ws2.Route(ws2.POST("/echo").To(echo))
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_go_restful_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/api/v1/ping"},
      {"POST", "/api/v2/echo"},
    ].sort)
  end

  # -------------------------------------------------------------------
  # net/http (stdlib) dedicated extractor tests
  # -------------------------------------------------------------------

  it "extracts net/http HandleFunc on default package name and on ServeMux variable" do
    source = <<-GO
      package main

      import "net/http"

      func main() {
          http.HandleFunc("/hello", helloHandler)
          m := http.NewServeMux()
          m.HandleFunc("/api/users", usersHandler)
          m.Handle("/api/old", oldHandler)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"ANY", "/api/old"},
      {"ANY", "/api/users"},
      {"ANY", "/hello"},
    ].sort)
  end

  it "keeps ServeMux bindings scoped and invalidates a reassigned receiver" do
    source = <<-GO
      package main
      import "net/http"
      type fakeMux struct{}
      func (fakeMux) HandleFunc(string, any) {}
      type fakeWrapper struct{ inner *http.ServeMux }
      func (fakeWrapper) HandleFunc(string, any) {}
      func live(http.ResponseWriter, *http.Request) {}
      func fakeHTTP(http.ResponseWriter, *http.Request) {}
      func realRoutes() {
          mux := http.NewServeMux()
          mux.HandleFunc("GET /live", live)
      }
      func lookalike() {
          mux := fakeMux{}
          mux.HandleFunc("/other-function", fakeHTTP)
      }
      func reassigned() {
          mux := http.NewServeMux()
          mux = fakeMux{}
          mux.HandleFunc("/reassigned", fakeHTTP)
      }
      func multiAssign() {
          mux, fake := http.NewServeMux(), fakeMux{}
          mux.HandleFunc("POST /multi", live)
          fake.HandleFunc("/multi-fake", fakeHTTP)
      }
      func typedVar() {
          var mux *http.ServeMux
          mux = http.NewServeMux()
          mux.HandleFunc("PUT /typed", live)
      }
      func blockShadow() {
          mux := http.NewServeMux()
          if true {
              mux := fakeMux{}
              mux.HandleFunc("/shadow-fake", fakeHTTP)
          }
          mux.HandleFunc("GET /after-shadow", live)
      }
      func blockReassign() {
          mux := http.NewServeMux()
          if true {
              mux = fakeMux{}
          }
          mux.HandleFunc("/after-reassign", fakeHTTP)
      }
      func nestedServeMuxLiteral() {
          mux := fakeWrapper{inner: &http.ServeMux{}}
          mux.HandleFunc("/nested-literal", fakeHTTP)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"HEAD", "/live"},
      {"HEAD", "/after-shadow"},
      {"GET", "/live"},
      {"GET", "/after-shadow"},
      {"POST", "/multi"},
      {"PUT", "/typed"},
    ].sort)
  end

  it "tracks ServeMux aliases from local bindings and typed parameters" do
    source = <<-GO
      package main
      import "net/http"
      type fakeMux struct{}
      func (fakeMux) HandleFunc(string, any) {}
      func aliases() {
          base := http.NewServeMux()
          first := base
          second := first
          second.HandleFunc("GET /alias", live)

          fake := fakeMux{}
          notMux := fake
          notMux.HandleFunc("/not-a-mux", live)
      }
      func parameterAlias(base *http.ServeMux) {
          alias := base
          alias.HandleFunc("POST /parameter-alias", live)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"HEAD", "/alias"},
      {"GET", "/alias"},
      {"POST", "/parameter-alias"},
    ].sort)
  end

  it "tracks ServeMux values allocated with the predeclared new function" do
    source = <<-GO
      package main
      import "net/http"
      type Mux = http.ServeMux
      type fakeMux struct{}
      func (fakeMux) HandleFunc(string, any) {}
      func allocated() {
          mux := new(http.ServeMux)
          mux.HandleFunc("GET /new", live)
          alias := new(Mux)
          alias.HandleFunc("POST /new-alias", live)

          new := func(http.ServeMux) *fakeMux { return nil }
          shadowed := new(http.ServeMux)
          shadowed.HandleFunc("GET /fake-new", live)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |route| {route.verb, route.path} }.sort!.should eq([
      {"HEAD", "/new"},
      {"GET", "/new"},
      {"POST", "/new-alias"},
    ].sort)
  end

  it "ignores new calls shadowed by a package function" do
    source = <<-GO
      package main
      import "net/http"
      type fakeMux struct{}
      func (fakeMux) HandleFunc(string, any) {}
      func new(http.ServeMux) *fakeMux { return nil }
      func register() {
          mux := new(http.ServeMux)
          mux.HandleFunc("GET /shadowed-new", live)
      }
      GO

    Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source).should be_empty
  end

  it "tracks package type aliases of net/http ServeMux" do
    source = <<-GO
      package main
      import "net/http"
      type Mux = http.ServeMux
      type ServeMux = http.ServeMux
      type Router = Mux
      type PointerMux = *http.ServeMux
      type DefinedMux http.ServeMux
      type DoubleMux = **http.ServeMux
      type fakeMux struct{}
      func (fakeMux) HandleFunc(string, any) {}
      func register(mux *Router) {
          mux.HandleFunc("GET /alias", live)
      }
      func namedAlias(mux *ServeMux) {
          mux.HandleFunc("GET /named-alias", live)
      }
      func typedVar() {
          var mux Mux
          mux.HandleFunc("POST /typed", live)
      }
      func literal() {
          mux := &Mux{}
          mux.HandleFunc("DELETE /literal", live)
      }
      func pointerAlias() {
          var mux PointerMux
          mux.HandleFunc("PUT /pointer-alias", live)
      }
      func localAlias() {
          type LocalMux = http.ServeMux
          type LocalRouter = LocalMux
          var mux LocalRouter
          mux.HandleFunc("GET /local-alias", live)
      }
      func localLiteral() {
          type LocalMux = http.ServeMux
          mux := &LocalMux{}
          mux.HandleFunc("POST /local-literal", live)
      }
      func localParameter() {
          type LocalMux = http.ServeMux
          type LocalRouter = LocalMux
          register := func(mux *LocalRouter) {
              mux.HandleFunc("POST /local-parameter", live)
          }
          register(http.NewServeMux())
      }
      func localNamedAlias() {
          type ServeMux = http.ServeMux
          var mux ServeMux
          mux.HandleFunc("POST /local-named-alias", live)
      }
      func shadowedAlias() {
          type Mux = fakeMux
          var mux Mux
          mux.HandleFunc("GET /not-a-mux", live)
      }
      func nestedShadow() {
          type LocalMux = http.ServeMux
          if true {
              type LocalMux = fakeMux
              var mux LocalMux
              mux.HandleFunc("GET /not-a-nested-mux", live)
          }
      }
      func definedType() {
          var mux DefinedMux
          mux.HandleFunc("GET /not-an-alias", live)
      }
      func doublePointer() {
          var mux DoubleMux
          mux.HandleFunc("GET /not-a-mux", live)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"HEAD", "/alias"},
      {"GET", "/alias"},
      {"HEAD", "/named-alias"},
      {"GET", "/named-alias"},
      {"POST", "/typed"},
      {"DELETE", "/literal"},
      {"PUT", "/pointer-alias"},
      {"HEAD", "/local-alias"},
      {"GET", "/local-alias"},
      {"POST", "/local-literal"},
      {"POST", "/local-parameter"},
      {"POST", "/local-named-alias"},
    ].sort)

    dot_import_source = <<-GO
      package main
      import . "net/http"
      type Mux = (ServeMux)
      func register(mux *Mux) {
          mux.HandleFunc("GET /dot-alias", live)
      }
      GO

    Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(dot_import_source).map { |r| {r.verb, r.path} }.sort!.should eq([
      {"HEAD", "/dot-alias"},
      {"GET", "/dot-alias"},
    ].sort)
  end

  it "uses ServeMux aliases exported from other package files" do
    route_source = <<-GO
      package api
      func register(mux *Router) {
          mux.HandleFunc("GET /cross-file", live)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(
      route_source,
      external_serve_mux_type_aliases: Set{"Mux", "Router"})

    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"HEAD", "/cross-file"},
      {"GET", "/cross-file"},
    ].sort)
  end

  it "resolves long reverse-ordered ServeMux type alias chains" do
    source = String.build do |io|
      io << "package main\nimport \"net/http\"\n"
      255.downto(1) do |index|
        io << "type Mux#{index} = Mux#{index - 1}\n"
      end
      io << "type Mux0 = http.ServeMux\n"
      io << "func register(mux *Mux255) { mux.HandleFunc(\"GET /alias-chain\", live) }\n"
    end

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |route| {route.verb, route.path} }.sort!.should eq([
      {"HEAD", "/alias-chain"},
      {"GET", "/alias-chain"},
    ].sort)
  end

  it "tracks dereferenced ServeMux allocations and aliases" do
    source = <<-GO
      package main
      import "net/http"
      type fakeMux struct{}
      func (fakeMux) HandleFunc(string, any) {}
      func dereferenced() {
          direct := *http.NewServeMux()
          direct.HandleFunc("GET /dereferenced", live)

          allocated := *new(http.ServeMux)
          allocated.HandleFunc("POST /dereferenced-new", live)

          pointer := http.NewServeMux()
          value := *pointer
          value.HandleFunc("POST /dereferenced-alias", live)

          fakePointer := &fakeMux{}
          fake := *fakePointer
          fake.HandleFunc("GET /dereferenced-fake", live)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |route| {route.verb, route.path} }.sort!.should eq([
      {"HEAD", "/dereferenced"},
      {"GET", "/dereferenced"},
      {"POST", "/dereferenced-new"},
      {"POST", "/dereferenced-alias"},
    ].sort)
  end

  it "uses package mux vars without leaking through local shadows" do
    source = <<-GO
      package api
      import "net/http"
      type fakeMux struct{}
      func (fakeMux) HandleFunc(string, any) {}
      func register() {
          mux.HandleFunc("GET /package", live)
          if true {
              mux := fakeMux{}
              mux.HandleFunc("GET /local", live)
          }
      }
      func fakeParameter(mux fakeMux) {
          mux.HandleFunc("GET /parameter", live)
      }
      func serveMuxParameter(mux *http.ServeMux) {
          alias := mux
          alias.HandleFunc("GET /parameter-mux", live)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source, external_serve_mux_vars: Set{"mux"})

    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/package"},
      {"GET", "/parameter-mux"},
      {"HEAD", "/package"},
      {"HEAD", "/parameter-mux"},
    ].sort)
  end

  it "does not resolve a dot-imported ServeMux through a package type shadow" do
    source = <<-GO
      package api
      import . "net/http"
      type ServeMux struct{}
      type Mux = ServeMux
      GO

    Noir::TreeSitterGoRouteExtractor.extract_net_http_type_aliases(source).should be_empty
  end

  it "does not treat a shadowed net/http import as the package" do
    source = <<-GO
      package main
      import "net/http"
      type fakeHTTP struct{}
      func (fakeHTTP) HandleFunc(string, any) {}
      func lookalike() {
          http.HandleFunc("/before", handler)
          if true {
              http := fakeHTTP{}
              http.HandleFunc("/not-an-endpoint", handler)
          }
          http.HandleFunc("/after", handler)
          if http := fakeHTTP{}; true {
              http.HandleFunc("/not-an-init-endpoint", handler)
          }
          http.HandleFunc("/after-init", handler)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map(&.path).should eq(["/before", "/after", "/after-init"])
  end

  it "does not treat a shadowed httptest import as a mock server" do
    source = <<-GO
      package main
      import (
          "net/http"
          "net/http/httptest"
      )
      type fakeTest struct{}
      func (fakeTest) NewServer(any) {}
      func routes() {
          mux := http.NewServeMux()
          mux.HandleFunc("GET /live", live)
          httptest := fakeTest{}
          httptest.NewServer(mux)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/live"},
      {"HEAD", "/live"},
    ].sort)
  end

  it "keeps package lookup available on a short declaration RHS" do
    source = <<-GO
      package main
      import "net/http"
      func routes() {
          http := http.NewServeMux()
          http.HandleFunc("GET /local", live)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/local"},
      {"HEAD", "/local"},
    ].sort)
  end

  it "supports import alias for net/http" do
    source = <<-GO
      package main
      import h "net/http"
      func main() {
          h.HandleFunc("/aliased", h)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([{"ANY", "/aliased"}])
  end

  it "supports net/http dot imports for the default mux and method constants" do
    source = <<-GO
      package main
      import . "net/http"
      func main() {
          HandleFunc(MethodGet+" /users", listUsers)
          mux := NewServeMux()
          mux.HandleFunc(MethodPost+" /users", createUser)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"HEAD", "/users"},
      {"GET", "/users"},
      {"POST", "/users"},
    ].sort)
  end

  it "normalizes dot-import DefaultServeMux test servers to the default router" do
    source = <<-GO
      package main
      import . "net/http"
      import ht "net/http/httptest"
      func production() {
          HandleFunc("/live", live)
      }
      func mock() {
          DefaultServeMux.HandleFunc("/mock", fake)
          ht.NewServer(DefaultServeMux)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([{"ANY", "/live"}])
  end

  it "mounts dot-import ServeMux instances on DefaultServeMux" do
    source = <<-GO
      package main
      import . "net/http"
      func main() {
          api := NewServeMux()
          api.HandleFunc("GET /users", listUsers)
          DefaultServeMux.Handle("/v1/", StripPrefix("/v1", api))
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/v1/users"},
      {"HEAD", "/v1/users"},
    ].sort)
  end

  it "supports Go 1.22+ method-in-pattern registrations (verb known at registration)" do
    source = <<-GO
      package main
      import "net/http"
      func main() {
          http.HandleFunc("POST /items", createItem)
          m := http.NewServeMux()
          m.HandleFunc("GET /items/{id}", getItem)
          m.HandleFunc("HEAD /head-only", headItem)
          m.HandleFunc("/legacy", legacy) // still ANY
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"ANY", "/legacy"},
      {"HEAD", "/head-only"},
      {"HEAD", "/items/{id}"},
      {"GET", "/items/{id}"},
      {"POST", "/items"},
    ].sort)
  end

  it "resolves net/http method constants in named route patterns" do
    source = <<-GO
      package main
      import h "net/http"
      const userPattern = h.MethodGet + " /users"
      func main() {
          mux := h.NewServeMux()
          mux.HandleFunc(userPattern, listUsers)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |route| {route.verb, route.path} }.sort!.should eq([
      {"GET", "/users"},
      {"HEAD", "/users"},
    ].sort)
  end

  it "preserves dot-imported method names shadowed by local constants" do
    source = <<-GO
      package main
      import . "net/http"
      const MethodGet = "PATCH"
      const itemPattern = MethodGet + " /items"
      func main() {
          mux := NewServeMux()
          mux.HandleFunc(itemPattern, updateItem)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map(&.verb).should eq(["PATCH"])
  end

  it "lets an explicit HEAD pattern replace GET even when wildcard names differ" do
    source = <<-GO
      package main
      import "net/http"
      func main() {
          mux := http.NewServeMux()
          mux.HandleFunc("GET /items/{id}", getItem)
          mux.HandleFunc("HEAD /items/{itemID}", headItem)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.count { |route| route.verb == "HEAD" }.should eq(1)
    routes.find! { |route| route.verb == "HEAD" }.raw_path.should eq("HEAD /items/{itemID}")
  end

  it "preserves exact ServeMux method tokens instead of uppercasing or fanning out unknown verbs" do
    source = <<-GO
      package main
      import "net/http"
      func main() {
          mux := http.NewServeMux()
          mux.HandleFunc("PROPFIND /dav", listDAV)
          mux.HandleFunc("get /case-sensitive", listLowercase)
          mux.HandleFunc("GET /items", listItems)
          mux.HandleFunc("not a host/x", invalid)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"HEAD", "/items"},
      {"GET", "/items"},
      {"PROPFIND", "/dav"},
      {"get", "/case-sensitive"},
    ].sort)
  end

  it "keeps the path of Go 1.22 ServeMux host patterns" do
    source = <<-GO
      package main
      import "net/http"
      func main() {
          m := http.NewServeMux()
          m.HandleFunc("api.example.com/v1/status", status)
          m.HandleFunc("DELETE api.example.com:8443/v1/items/{id}", deleteItem)
          m.HandleFunc("not a host/x", nope)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"ANY", "/v1/status"},
      {"DELETE", "/v1/items/{id}"},
    ].sort)
  end

  it "keeps implicit HEAD routes when explicit HEAD patterns use another host" do
    source = <<-GO
      package main
      import "net/http"
      func main() {
          mux := http.NewServeMux()
          mux.HandleFunc("GET api.example.com/items/{id}", getItem)
          mux.HandleFunc("HEAD admin.example.com/items/{itemID}", headItem)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.select { |route| route.verb == "HEAD" }.map(&.raw_path).sort!.should eq([
      "GET api.example.com/items/{id}",
      "HEAD admin.example.com/items/{itemID}",
    ].sort)
  end

  it "treats a trailing rest wildcard like a subtree when resolving HEAD overrides" do
    source = <<-GO
      package main
      import "net/http"
      func main() {
          mux := http.NewServeMux()
          mux.HandleFunc("GET /files/{path...}", getFile)
          mux.HandleFunc("HEAD /files/", headFile)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.count { |route| route.verb == "HEAD" }.should eq(1)
    routes.find! { |route| route.verb == "HEAD" }.raw_path.should eq("HEAD /files/")
  end

  it "normalizes Go 1.22 ServeMux end-of-path wildcard patterns" do
    source = <<-GO
      package main
      import "net/http"
      func main() {
          mux := http.NewServeMux()
          mux.HandleFunc("GET /{$}", showRoot)
          mux.HandleFunc("GET /admin/{$}", showAdminRoot)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"HEAD", "/"},
      {"HEAD", "/admin/"},
      {"GET", "/"},
      {"GET", "/admin/"},
    ].sort)
  end

  it "skips net/http registrations of a function that serves them with httptest" do
    source = <<-GO
      package unittest
      import (
          "net/http"
          "net/http/httptest"
          "testing"
      )
      func main() {
          mux := http.NewServeMux()
          mux.HandleFunc("/api/items", items)
          http.ListenAndServe(":8080", mux)
      }
      // A test helper outside a _test.go file: its mux only serves httptest.
      func NewMockServer(t testing.TB) *httptest.Server {
          mux := http.NewServeMux()
          mux.HandleFunc("/mock/ping", ping)
          mux.Handle("/", http.NotFoundHandler())
          server := httptest.NewServer(mux)
          t.Cleanup(server.Close)
          return server
      }
      // Recording a response is not serving one.
      func render() {
          mux := http.NewServeMux()
          mux.HandleFunc("/internal/render", render)
          rec := httptest.NewRecorder()
          mux.ServeHTTP(rec, nil)
      }
      func admin() {
          // A comment is not a call: httptest.NewServer(mux)
          http.HandleFunc("/admin", admin)
      }
      func mixed() {
          // The default mux is live even though this function also starts a
          // test server for a separate mock mux.
          http.HandleFunc("/real-from-mixed", real)
          mock := http.NewServeMux()
          mock.HandleFunc("/mock-from-mixed", fake)
          httptest.NewServer(mock)
      }
      func nestedMock() {
          mux := http.NewServeMux()
          mux.HandleFunc("/outer-live", real)
          func() {
              mux := http.NewServeMux()
              mux.HandleFunc("/inner-mock", fake)
              httptest.NewServer(mux)
          }()
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map(&.path).sort!.should eq ["/admin", "/api/items", "/internal/render", "/outer-live", "/real-from-mixed"]
  end

  it "extracts request params from resolved net/http handler and helper bodies" do
    route_source = <<-GO
      package api
      import "net/http"
      func Routes() {
          mux := http.NewServeMux()
          mux.HandleFunc("GET /v1/entries", handler.getEntriesHandler)
      }
      GO

    handler_source = <<-GO
      package api
      import "net/http"
      type handler struct{}
      func (h *handler) getEntriesHandler(w http.ResponseWriter, r *http.Request) {
          h.findEntries(w, r)
      }
      func (h *handler) findEntries(w http.ResponseWriter, r *http.Request) {
          status := request.QueryStringParamList(r, "status")
          _ = status
          _ = r.URL.Query().Get("starred")
          _ = r.PathValue("entryID")
          _ = r.Header.Get("X-Auth-Token")
          configureFilters(r)
      }
      func configureFilters(r *http.Request) {
          _ = request.HasQueryParam(r, "before")
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(route_source)
    external_methods = Noir::GoCalleeExtractor.collect_method_bodies(handler_source, "handler.go")
    external_functions = Noir::GoCalleeExtractor.collect_function_bodies(handler_source, "handler.go")

    params = Noir::GoRequestParamExtractor.params_for_routes(
      route_source,
      routes,
      external_functions,
      external_methods
    )

    params[{routes.first.offset, "GET", routes.first.path}].map { |p| {p.name, p.param_type} }.sort!.should eq([
      {"X-Auth-Token", "header"},
      {"before", "query"},
      {"entryID", "path"},
      {"starred", "query"},
      {"status", "query"},
    ].sort)
  end

  it "retains every prefix when the same ServeMux is mounted more than once" do
    source = <<-GO
      package main
      import "net/http"
      func main() {
          api := http.NewServeMux()
          api.HandleFunc("GET /items", listItems)
          v1 := http.NewServeMux()
          v1.Handle("/v1/", http.StripPrefix("/v1", api))
          admin := http.NewServeMux()
          admin.Handle("/admin/", http.StripPrefix("/admin", api))
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map(&.path).uniq!.sort!.should eq(["/admin/items", "/v1/items"])
  end

  it "composes prefixes through nested ServeMux mounts" do
    source = <<-GO
      package main
      import "net/http"
      func main() {
          api := http.NewServeMux()
          api.HandleFunc("GET /items", listItems)
          v1 := http.NewServeMux()
          v1.Handle("/v1/", http.StripPrefix("/v1", api))
          root := http.NewServeMux()
          root.Handle("/admin/", http.StripPrefix("/admin", v1))
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map(&.path).uniq!.should eq(["/admin/v1/items"])
  end

  it "reads registrations on a *http.ServeMux parameter, only inside its function" do
    source = <<-GO
      package fileserver

      import (
          "net/http"
          "github.com/go-chi/chi/v5"
      )

      func (s *S) RegisterRoutes(mux *http.ServeMux, other http.Handler) {
          mux.HandleFunc("/file/{uid}", s.serve)
          other.Handle("/not-a-mux", h)
      }

      func chiRoutes() {
          mux := chi.NewRouter()
          mux.HandleFunc("/chi-only", h)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([{"ANY", "/file/{uid}"}])
  end

  it "takes the verb from a handler wrapper named for one HTTP verb" do
    source = <<-GO
      package server

      import (
          "net/http"
          "example.com/app/internal/httphandler"
      )

      func New(mux *http.ServeMux) {
          mux.Handle("/healthz", httphandler.GET(httphandler.Func(health), nil))
          mux.Handle("/hook", POST(hook))
          mux.Handle("/any", httphandler.Get(h))
          mux.Handle("/wrapped", middleware(httphandler.GET(h, nil)))
          mux.Handle("/fallback", httphandler.GET(httphandler.Func(h), frontend))
          mux.Handle("/cached", cache.GET(key))
          mux.Handle("/metric", metrics.POST("x"))
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"ANY", "/any"},
      {"ANY", "/cached"},
      {"ANY", "/fallback"},
      {"ANY", "/metric"},
      {"ANY", "/wrapped"},
      {"GET", "/healthz"},
      {"POST", "/hook"},
    ])
  end

  it "resolves a route pattern built from a package constant" do
    source = <<-GO
      package fileserver

      import "net/http"

      func Register(mux *http.ServeMux) {
          mux.Handle("GET "+exportRoute, h)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source, external_string_values: {"exportRoute" => "/file/users/{id}/export"})
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/file/users/{id}/export"},
      {"HEAD", "/file/users/{id}/export"},
    ].sort)
  end

  it "ignores HandleFunc on non-http / non-tracked receivers (e.g. chi router in same file)" do
    source = <<-GO
      package main
      import (
          "net/http"
          "github.com/go-chi/chi/v5"
      )
      func main() {
          r := chi.NewRouter()
          r.HandleFunc("/chi-one", chiH)   // chi's — must be ignored by net/http extractor
          http.HandleFunc("/real-http", h)
          m := http.NewServeMux()
          m.HandleFunc("/also-real", h2)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"ANY", "/also-real"},
      {"ANY", "/real-http"},
    ].sort)
  end

  it "extracts http.Handle (not just HandleFunc) identically" do
    source = <<-GO
      package main
      import "net/http"
      func main() {
          http.Handle("/handle", handler)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([{"ANY", "/handle"}])
  end

  it "supports Go 1.22+ QUERY method-in-pattern registrations" do
    source = <<-GO
      package main
      import "net/http"
      func main() {
          mux := http.NewServeMux()
          mux.HandleFunc("QUERY /search", searchHandler)
          mux.Handle("QUERY /advanced-search", advancedHandler)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"QUERY", "/advanced-search"},
      {"QUERY", "/search"},
    ].sort)
  end

  it "detects HTTP QUERY and other methods from r.Method equality comparisons in handler bodies" do
    source = <<-GO
      package main
      import "net/http"
      func main() {
          http.HandleFunc("/query-if", func(w http.ResponseWriter, r *http.Request) {
              if r.Method == "QUERY" {
                  w.Write([]byte("query response"))
              }
          })
          http.HandleFunc("/query-const", func(w http.ResponseWriter, r *http.Request) {
              if r.Method == http.MethodQuery {
                  w.Write([]byte("const query"))
              }
          })
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"QUERY", "/query-const"},
      {"QUERY", "/query-if"},
    ].sort)
  end

  it "detects HTTP QUERY and other methods from switch r.Method statements" do
    source = <<-GO
      package main
      import "net/http"
      func main() {
          http.HandleFunc("/multi", func(w http.ResponseWriter, r *http.Request) {
              switch r.Method {
              case "GET":
                  w.Write([]byte("get"))
              case "QUERY":
                  w.Write([]byte("query"))
              case http.MethodPost:
                  w.Write([]byte("post"))
              }
          })
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/multi"},
      {"POST", "/multi"},
      {"QUERY", "/multi"},
    ].sort)
  end

  it "resolves named functions and methods with r.Method checks" do
    source = <<-GO
      package main
      import "net/http"

      func handleSearch(w http.ResponseWriter, r *http.Request) {
          if r.Method == "QUERY" {
              w.Write([]byte("query"))
          }
      }

      type Server struct{}
      func (s *Server) handleItems(w http.ResponseWriter, r *http.Request) {
          switch r.Method {
          case http.MethodQuery:
              w.Write([]byte("query"))
          }
      }

      func main() {
          s := &Server{}
          http.HandleFunc("/search", handleSearch)
          http.HandleFunc("/items", s.handleItems)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"QUERY", "/items"},
      {"QUERY", "/search"},
    ].sort)
  end

  it "keeps ANY fan-out when a handler only checks OPTIONS (CORS preflight)" do
    source = <<-GO
      package main

      import "net/http"

      func main() {
          mux := http.NewServeMux()
          mux.HandleFunc("/cors", func(w http.ResponseWriter, r *http.Request) {
              if r.Method == http.MethodOptions {
                  w.WriteHeader(http.StatusNoContent)
                  return
              }
              w.Write([]byte("ok"))
          })
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([{"ANY", "/cors"}])
  end

  it "extracts Fiber-style Query routes and Add forms (RFC 10008)" do
    source = <<-GO
      package main
      import (
          fiber "github.com/gofiber/fiber/v2"
      )
      func main() {
          app := fiber.New()
          app.Query("/search", searchHandler)

          api := app.Group("/api")
          api.Query("/items", itemsHandler)

          app.Add(fiber.MethodQuery, "/add-const", constHandler)
          app.Add("QUERY", "/add-string", stringHandler)
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source, handle_method: "Add")
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"QUERY", "/search"},
      {"QUERY", "/api/items"},
      {"QUERY", "/add-const"},
      {"QUERY", "/add-string"},
    ])
  end

  it "does not read a verb-named call on a handler's request value as a route" do
    source = <<-GO
      package main
      func Inject(ctx *fiber.Ctx, id string) {
          _ = ctx.Get("Host", constant.SiteDefaultHost)
      }
      func Show(r *ghttp.Request) {
          r.Get("name", defaultName)
      }
      func Echo(c echo.Context) error {
          c.Get("user", fallbackUser)
          return nil
      }
      func setup(app *fiber.App) {
          app.Get("/ok", handler)
          app.Use(func(c *fiber.Ctx) error {
              app.Get("/inner", innerHandler)
              return c.Next()
          })
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/ok"},
      {"GET", "/inner"},
    ])
  end

  it "reads a router declared over a handler's request value in an inner scope" do
    source = <<-GO
      package main
      func Handler(c *gin.Context) {
          c.Get("phantom", fallback)
          func() {
              c := gin.New()
              c.GET("/c3", h)
          }()
          for _, c := range routers {
              c.GET("/ranged", h)
          }
          {
              var c = gin.New()
              c.GET("/var", h)
          }
      }
      func Start(ctx context.Context) {
          if true {
              ctx := fiber.New()
              ctx.Get("/d3", fh)
          }
      }
      func Later(c *fiber.Ctx) {
          if true {
              c.Get("Host", defaultHost)
          }
          if c := fiber.New(); c != nil {
              c.Get("/init", fh)
          }
      }
      func Typed(c *gin.Context, v interface{}) {
          switch c := v.(type) {
          case *gin.Engine:
              c.GET("/typed", h)
          }
      }
      func Selected(c *fiber.Ctx, apps chan *fiber.App) {
          select {
          case c := <-apps:
              c.Get("/selected", fh)
          }
          {
              c, err := newApp()
              _ = err
              c.Get("/pair", fh)
          }
          c.Get("Host", "after")
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/c3"},
      {"GET", "/ranged"},
      {"GET", "/var"},
      {"GET", "/d3"},
      {"GET", "/init"},
      {"GET", "/typed"},
      {"GET", "/selected"},
      {"GET", "/pair"},
    ])
  end
end

describe "Noir::TreeSitterGoRouteExtractor builder slices" do
  it "reads appends off the syntax tree, not comments or strings" do
    source = <<-GO
      package router
      func init() {
          // list = append(list, regB)
          s := "list = append(list, regB)"
          list = append(list, regA, other)
      }
      GO
    Noir::TreeSitterGoRouteExtractor.collect_builder_slice_appends(source, Set{"regA", "regB"}).should eq({"list" => ["regA"]})
  end

  it "does not count an append to a function-local slice of the same name" do
    source = <<-GO
      package router
      func init() { routers = append(routers, regA) }
      func SetupAdmin(r *gin.Engine) {
          routers := []func(*gin.RouterGroup){}
          routers = append(routers, regB)
      }
      GO
    Noir::TreeSitterGoRouteExtractor.collect_builder_slice_appends(source, Set{"regA", "regB"}).should eq({"routers" => ["regA"]})
  end

  it "does not read a loop in a closure over the outer function's local slice" do
    source = <<-GO
      package router
      func Setup(r *gin.Engine) {
          v1 := r.Group("/v1")
          for _, f := range routers {
              f(v1)
          }
      }
      func SetupAdmin(r *gin.Engine) {
          routers := []func(*gin.RouterGroup){regB}
          adm := r.Group("/admin")
          run := func() {
              for _, f := range routers {
                  f(adm)
              }
          }
          run()
      }
      GO
    calls = Noir::TreeSitterGoRouteExtractor.collect_router_builder_callsites(source, Set{"regA", "regB"}, {"v1" => "/v1", "adm" => "/admin"}, {"routers" => ["regA"]})
    calls.map { |(fn, arg, _, _)| {fn, arg} }.should eq([{"regA", "v1"}])
  end

  it "does not expand a loop over more appended builders than the cap, in linear time" do
    count = Noir::TreeSitterGoRouteExtractor::MAX_SLICE_BUILDERS + 1
    builders = (0...count).map { |i| "reg#{i}" }
    source = <<-GO
      package router
      func Init(r *gin.Engine) {
          v := r.Group("/v1")
          for _, f := range list {
              f(v)
          }
      }
      GO
    started = Time.instant
    calls = Noir::TreeSitterGoRouteExtractor.collect_router_builder_callsites(source, builders.to_set, {"v" => "/v1"}, {"list" => builders})
    (Time.instant - started).should be < 2.seconds
    calls.should be_empty
    capped = builders[0, count - 1]
    Noir::TreeSitterGoRouteExtractor.collect_router_builder_callsites(source, capped.to_set, {"v" => "/v1"}, {"list" => capped}).size.should eq(count - 1)
  end
end

describe "Noir::TreeSitterGoRouteExtractor string factories" do
  it "resolves a zero-argument string method only from a concrete return" do
    source = <<-GO
      package todoist
      type Migration struct{}
      func (m *Migration) Name() string { return "todoist" }
      GO

    Noir::TreeSitterGoRouteExtractor.extract_string_method_constant(source, "Migration", "Name").should eq("todoist")

    constant = <<-GO
      package todoist
      const migrationName = "todoist"
      type Migration struct{}
      func (m *Migration) Name() string { return migrationName }
      GO

    Noir::TreeSitterGoRouteExtractor.extract_string_method_constant(constant, "Migration", "Name").should eq("todoist")
  end

  it "keeps a factory method unresolved when its return is dynamic or ambiguous" do
    dynamic = <<-GO
      package todoist
      type Migration struct{}
      func (m *Migration) Name() string { return os.Getenv("MIGRATION") }
      GO
    shadowed = <<-GO
      package todoist
      type Migration struct{}
      var label = os.Getenv("MIGRATION")
      func unrelated() { label := "todoist"; _ = label }
      func (m *Migration) Name() string { return label }
      GO
    ambiguous = <<-GO
      package todoist
      type Migration struct{}
      func (m *Migration) Name() string { if m == nil { return "todoist" }; return "other" }
      GO

    Noir::TreeSitterGoRouteExtractor.extract_string_method_constant(dynamic, "Migration", "Name").should be_nil
    Noir::TreeSitterGoRouteExtractor.extract_string_method_constant(shadowed, "Migration", "Name").should be_nil
    Noir::TreeSitterGoRouteExtractor.extract_string_method_constant(ambiguous, "Migration", "Name").should be_nil
  end

  it "ties repeated Name calls to the same factory binding" do
    source = <<-GO
      package handler
      type Web struct { MigrationStruct func() Migrator }
      func (mw *Web) Register(g *echo.Group) {
          ms := mw.MigrationStruct()
          g.GET("/"+ms.Name()+"/auth", handler)
          g.POST("/"+ms.Name()+"/migrate", handler)
      }
      GO

    Noir::TreeSitterGoRouteExtractor.router_builder_name_factory_fields(source, Set{"Register"}).should eq({"Register" => Set{"MigrationStruct"}})

    rebound = source.sub("g.POST", "ms = mw.MigrationStruct()\n    g.POST")
    Noir::TreeSitterGoRouteExtractor.router_builder_name_factory_fields(rebound, Set{"Register"}).should be_empty
    foreign = source.sub("ms := mw.", "other := &Web{}\n    ms := other.")
    Noir::TreeSitterGoRouteExtractor.router_builder_name_factory_fields(foreign, Set{"Register"}).should be_empty
  end

  it "leaves multiple Name calls unresolved when the seed would be ambiguous" do
    source = <<-GO
      package handler
      type Web struct { MigrationStruct func() Migrator }
      func (mw *Web) Register(g *echo.Group) {
          ms := mw.MigrationStruct()
          other := lookup()
          g.GET("/"+ms.Name()+"/auth", handler)
          g.GET("/"+other.Name()+"/other", handler)
      }
      GO

    Noir::TreeSitterGoRouteExtractor.router_builder_name_factory_fields(source, Set{"Register"}).should eq(Hash(String, Set(String)).new)
  end
end
