require "spec"
require "../../../src/miniparsers/go_route_extractor_ts"
require "../../../src/miniparsers/go_request_param_extractor"

private def request_keys(body : String, method = "GET", signature = "w http.ResponseWriter, r *http.Request", preamble = "", imports = "import \"net/http\"")
  source = "package app\n#{imports}\n#{preamble}\nfunc handler(#{signature}) {\n#{body}\n}"
  files = {"/app/handler.go" => source}
  bodies = Noir::GoCalleeExtractor::LazyPackageBodies.new(files)
  resolver = Noir::GoRequestParamExtractor::Resolver.new(bodies, files, {} of String => String)
  Noir::GoRequestParamExtractor.params_for_body(bodies.functions_for("/app")["handler"], method, resolver)
    .map { |param| {param.name, param.param_type} }.sort!
end

describe "Go request read boundaries" do
  it "pairs mixed field and local assignment values" do
    request_keys(%(var q url.Values; obj.field, q = other, r.URL.Query(); q.Get("real"))).should eq([{"real", "query"}])
  end

  it "keeps a query alias inside its declaration scope" do
    request_keys(%(q.Get("ghost"); { q := r.URL.Query(); q.Get("real") }; q.Get("ghost")), signature: "r *http.Request, q url.Values").should eq([{"real", "query"}])
  end

  it "resolves an if initializer without retaining a reassigned alias" do
    request_keys(%(if q := r.URL.Query(); flag { q.Get("real"); q = other; q.Get("ghost") })).should eq([{"real", "query"}])
  end

  it "does not mistake a callback's parameters for the handler's" do
    request_keys(%(actual.Header.Get("real"); r.Header.Get("ghost")), signature: "callback func(r *http.Request), actual *http.Request").should eq([{"real", "header"}])
  end

  it "recognizes Unicode request parameter names" do
    request_keys(%(요청.Header.Get("real"); response.Header.Get("ghost")), signature: "요청 *http.Request").should eq([{"real", "header"}])
  end

  it "recognizes comments inside a parameter declaration" do
    request_keys(%(r.Header.Get("real"); response.Header.Get("ghost")), signature: "r /* incoming */ *http.Request").should eq([{"real", "header"}])
  end

  it "resolves a constant local to a switch case" do
    request_keys(%(switch r.Method { case "GET": const key = "real"; r.Cookie(key) })).should eq([{"real", "cookie"}])
  end

  it "reads a range initializer before introducing its variable" do
    request_keys(%(key := "outer"; for _, key := range []string{key} { r.Cookie(key) })).should eq([{"outer", "cookie"}])
  end

  it "follows a closure declared with var" do
    request_keys(%(var read = func() { r.Cookie("real") }; read())).should eq([{"real", "cookie"}])
  end

  it "keeps every possible conditional closure assignment" do
    request_keys(%(read := func() { r.Cookie("one") }; if flag { read = func() { r.Cookie("two") } }; read())).should eq([{"one", "cookie"}, {"two", "cookie"}])
  end

  it "reads a captured variable at invocation after reassignment" do
    request_keys(%(key := "old"; read := func() { r.Cookie(key) }; key = "real"; read())).should eq([{"real", "cookie"}])
  end

  it "keeps captured bindings separate from caller-local shadows" do
    request_keys(%(key := "real"; read := func() { r.Cookie(key) }; { key := "ghost"; read(); _ = key })).should eq([{"real", "cookie"}])
  end

  it "follows nested closure capture times" do
    request_keys(%(key := "old"; outer := func() { inner := func() { r.Cookie(key) }; inner() }; key = "real"; outer())).should eq([{"real", "cookie"}])
  end

  it "keeps package constants outside a sibling local scope" do
    request_keys(%({ key := "inner"; r.Cookie(key) }; r.Cookie(key)), preamble: %(const key = "outer")).should eq([{"inner", "cookie"}, {"outer", "cookie"}])
  end

  it "does not borrow a package constant for an unbound string parameter" do
    request_keys(%(r.Cookie(key)), signature: "r *http.Request, key string", preamble: %(const key = "ghost")).should be_empty
  end

  it "resolves every value in parallel local declarations" do
    request_keys(%(a, b := "one", "two"; r.Cookie(a); r.Cookie(b))).should eq([{"one", "cookie"}, {"two", "cookie"}])
  end

  it "keeps literal-key reads in a called local closure" do
    request_keys(%(read := func() { r.Cookie("real") }; read())).should eq([{"real", "cookie"}])
  end

  it "follows a reassigned local closure instead of its unused predecessor" do
    request_keys(%(read := func() { r.Cookie("ghost") }; read = func() { r.Cookie("real") }; read())).should eq([{"real", "cookie"}])
  end

  it "does not let a closure return terminate its caller" do
    request_keys(%(func() { r.Cookie("inside"); return }(); r.Cookie("after"))).should eq([{"after", "cookie"}, {"inside", "cookie"}])
  end

  it "does not reuse an outer key for a shadowing range variable" do
    request_keys(%(key := "outside"; r.Cookie(key); for _, key := range []string{"one", "two"} { r.Cookie(key) })).should eq([{"one", "cookie"}, {"outside", "cookie"}, {"two", "cookie"}])
  end

  it "recognizes aliases of request header maps" do
    request_keys(%(headers := r.Header; headers.Get("X"); headers["ghost"] = nil; values := headers["Y"])).should eq([{"X", "header"}, {"Y", "header"}])
  end

  it "retains reads on request copies made by WithContext and Clone" do
    request_keys(%(r.WithContext(ctx).Cookie("context"); r.Clone(ctx).FormValue("clone"))).should eq([{"clone", "query"}, {"context", "cookie"}])
  end

  it "recognizes package type aliases for incoming requests" do
    request_keys(%(r.Header.Get("real"); resp.Header.Get("ghost")), signature: "r *Incoming", preamble: "type Incoming = http.Request").should eq([{"real", "header"}])
  end

  it "rejects request lookalike types from other imports" do
    request_keys(%(r.Header.Get("ghost")), signature: "r *other.Request", imports: %(import other "example.com/other")).should be_empty
  end

  it "includes a switch fallthrough and excludes unreachable cases" do
    request_keys(%(switch r.Method { case "GET": r.Cookie("first"); fallthrough; case "POST": r.Cookie("second"); default: r.Cookie("ghost") })).should eq([{"first", "cookie"}, {"second", "cookie"}])
  end

  it "stops after a selected switch case returns" do
    request_keys(%(switch r.Method { case "GET": r.Cookie("real"); return }; r.Cookie("ghost"))).should eq([{"real", "cookie"}])
  end

  it "skips a short-circuited condition accessor" do
    request_keys(%(if r.Method == "GET" || check(r.Header.Get("ghost")) { r.Cookie("real") })).should eq([{"real", "cookie"}])
  end

  it "keeps both branches when the serving method is unknown" do
    request_keys(%(if r.Method == "POST" { r.Cookie("post") } else { r.Cookie("other") }), method: "ANY").should eq([{"other", "cookie"}, {"post", "cookie"}])
  end

  it "keeps conditions on a reassigned request unknown" do
    request_keys(%(original := r; r = other; if r.Method == "POST" { original.Cookie("maybe") })).should eq([{"maybe", "cookie"}])
  end
end

describe "Go request line readers" do
  it "skips quoted examples and decodes complete header keys" do
    params = Noir::GoRequestParamExtractor.header_params(%(log.Print(`r.Header.Get("ghost")`); r.Header.Values("X-\\u03a9")))
    params.map(&.name).should eq(["X-Ω"])
  end

  it "does not report partial query keys or map writes" do
    params = Noir::GoRequestParamExtractor.query_params(%(r.URL.Query().Get("ghost" + suffix); r.URL.Query()["write"] = nil; q := r.URL.Query()[`real`]))
    params.map(&.name).should eq(["real"])
  end

  it "keeps form read operands and filters context-only accessors" do
    params = Noir::GoRequestParamExtractor.line_params(%(r.Form["write"] = r.PostForm["real"]; c.Param("ghost"); c.Query("ghost")), "GET")
    params.map { |p| {p.name, p.param_type} }.should eq([{"real", "form"}])
  end

  it "applies form-value types separately per method" do
    %w[GET POST].map do |method|
      Noir::GoRequestParamExtractor.line_params(%(r.FormValue("mixed")), method).first.param_type
    end.should eq(%w[query form])
  end

  it "admits tab-separated functions and compact receiver declarations" do
    files = {"/app/handlers.go" => "package app\nfunc\tHandler() {}\nfunc(s *Server) Get() {}\n"}
    bodies = Noir::GoRequestParamExtractor.lazy_package_bodies_for_dirs(files, Set{"/app"})
    bodies.functions_for("/app").keys.should eq(["Handler"])
    bodies.methods_for("/app").keys.should eq(["Get"])
  end
end

describe "Go request read accuracy" do
  it "ignores request examples inside strings" do
    request_keys(%(log.Print(`r.FormValue("ghost")`); r.FormValue("real"))).should eq([{"real", "query"}])
  end

  it "does not truncate dynamic key expressions to literal prefixes" do
    request_keys(%(r.URL.Query().Get("ghost" + suffix); r.Cookie("ghost" + suffix); r.FormValue("real"))).should eq([{"real", "query"}])
  end

  it "decodes escaped request keys as Go string bytes and code points" do
    request_keys(%(r.Header.Get("X-\\u03a9"); r.URL.Query().Get("key-\\xc3\\xa9"))).should eq([{"X-Ω", "header"}, {"key-é", "query"}])
  end

  it "drops carriage returns from raw string keys" do
    request_keys("r.Cookie(`ses\rsion`)").should eq([{"session", "cookie"}])
  end

  it "rejects headers on unrelated nested fields" do
    request_keys(%(client.r.Header.Get("ghost"); r.Header.Get("real"))).should eq([{"real", "header"}])
  end

  it "rejects cookies on unrelated receivers" do
    request_keys(%(jar.Cookie("ghost"); r.Cookie("real"))).should eq([{"real", "cookie"}])
  end

  it "rejects form readers on unrelated receivers" do
    request_keys(%(cache.FormValue("ghost"); r.FormValue("real"))).should eq([{"real", "query"}])
  end

  it "ignores form map writes while keeping their read operands" do
    request_keys(%(r.Form["ghost"] = r.Form["real"]; r.PostForm["also-ghost"] += "x")).should eq([{"real", "query"}])
  end

  it "reads directly indexed query values" do
    request_keys(%(x := r.URL.Query()["filter"]; r.URL.Query()["ghost"] = nil)).should eq([{"filter", "query"}])
  end

  it "reads raw query alias keys and ignores alias writes" do
    request_keys(%(q := r.URL.Query(); q.Has(`enabled`); x := q[`filter`]; q[`ghost`] = nil)).should eq([{"enabled", "query"}, {"filter", "query"}])
  end

  it "reads parsed form membership tests" do
    request_keys(%(r.Form.Has("mixed"); r.PostForm.Has("body"))).should eq([{"body", "form"}, {"mixed", "query"}])
  end

  it "resolves local string constants" do
    request_keys(%(const key = "local"; r.URL.Query().Get(key))).should eq([{"local", "query"}])
  end

  it "resolves local string variables at each call" do
    request_keys(%(key := "first"; r.Cookie(key); key = "second"; r.Cookie(key))).should eq([{"first", "cookie"}, {"second", "cookie"}])
  end

  it "does not rewrite constant names inside unrelated string literals" do
    request_keys(%(r.Header.Get("the key"); r.Cookie(key)), preamble: %(const key = "actual")).should eq([{"actual", "cookie"}, {"the key", "header"}])
  end

  it "resolves concatenated literal and constant keys" do
    request_keys(%(const prefix = "X-"; r.Header.Get(prefix + "ID"))).should eq([{"X-ID", "header"}])
  end

  it "does not attribute reads in an uncalled closure" do
    request_keys(%(unused := func() { r.Cookie("ghost") }; r.Cookie("real"))).should eq([{"real", "cookie"}])
  end

  it "keeps immediately invoked closure reads" do
    request_keys(%(func() { r.Cookie("real") }())).should eq([{"real", "cookie"}])
  end

  it "prunes parenthesized method conditions" do
    request_keys(%(if (r.Method == http.MethodPost) { r.Cookie("ghost") }; r.Cookie("real"))).should eq([{"real", "cookie"}])
  end

  it "prunes reversed method comparisons" do
    request_keys(%(if "POST" == r.Method { r.Cookie("ghost") }; r.Cookie("real"))).should eq([{"real", "cookie"}])
  end

  it "prunes negated method conditions" do
    request_keys(%(if !(r.Method == "GET") { r.Cookie("ghost") }; r.Cookie("real"))).should eq([{"real", "cookie"}])
  end

  it "prunes impossible conjunctions while retaining unknown alternatives" do
    request_keys(%(if r.Method == "POST" && flag { r.Cookie("ghost") }; if r.Method == "POST" || flag { r.Cookie("maybe") })).should eq([{"maybe", "cookie"}])
  end

  it "stops after both branches return" do
    request_keys(%(if flag { return } else { return }; r.Cookie("ghost"))).should be_empty
  end

  it "selects the matching method switch case" do
    request_keys(%(switch r.Method { case "POST": r.Cookie("ghost"); case "GET": r.Cookie("real"); default: r.Cookie("other") })).should eq([{"real", "cookie"}])
  end

  it "recognizes every grouped request parameter" do
    request_keys(%(first.Header.Get("one"); second.Header.Get("two")), signature: "w http.ResponseWriter, first, second *http.Request").should eq([{"one", "header"}, {"two", "header"}])
  end

  it "recognizes imported net/http aliases" do
    request_keys(%(r.Header.Get("real"); resp.Header.Get("ghost")), signature: "w h.ResponseWriter, r *h.Request", imports: %(import h "net/http")).should eq([{"real", "header"}])
  end

  it "tracks aliases of the incoming request" do
    request_keys(%(req := r; req.Header.Get("alias"); req = other; req.Header.Get("ghost"))).should eq([{"alias", "header"}])
  end

  it "does not retain query provenance after reassignment" do
    request_keys(%(q := r.URL.Query(); q.Get("real"); q = other; q.Get("ghost"))).should eq([{"real", "query"}])
  end

  it "reads raw and concatenated package constants" do
    request_keys(%(r.Header.Get(key)), preamble: %(const prefix = `X-`\nconst key = prefix + "ID")).should eq([{"X-ID", "header"}])
  end

  it "expands fixed string arrays with raw literal keys" do
    request_keys(%(for _, key := range [2]string{`one`, `two`} { r.Cookie(key) })).should eq([{"one", "cookie"}, {"two", "cookie"}])
  end

  it "recognizes whitespace in query alias selectors" do
    request_keys("q := r . URL . Query(); q.Get(\"real\")").should eq([{"real", "query"}])
  end

  it "keeps query and header reads in nested arguments" do
    request_keys(%(sink(wrap(r.Header.Get("X")), r.URL.Query().Get("q")))).should eq([{"X", "header"}, {"q", "query"}])
  end

  it "does not treat an unbound helper default as a key" do
    request_keys(%(QueryParam(r, dynamic, "fallback"))).should be_empty
  end
end

describe "Go review regressions" do
  it "reads a called closure wrapped in parentheses" do
    request_keys(%(read := (func() { r.Cookie("real") }); read())).should eq([{"real", "cookie"}])
  end

  it "does not use the helper fallback for a PathValue lookalike" do
    request_keys(%(cache.PathValue("ghost"); r.PathValue("real"); pkg.PathValue(r, "helper"))).should eq([{"helper", "path"}, {"real", "path"}])
  end

  it "reads a locally bound closure registered as an HTTP handler" do
    source = <<-GO
      package app
      import "net/http"
      func main() {
        local := func(w http.ResponseWriter, r *http.Request) { r.Cookie("real") }
        http.HandleFunc("GET /local", local)
      }
      GO
    files = {"/app/main.go" => source}
    bodies = Noir::GoCalleeExtractor::LazyPackageBodies.new(files)
    resolver = Noir::GoRequestParamExtractor::Resolver.new(bodies, files, {} of String => String)
    routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
    params = Noir::GoRequestParamExtractor.params_for_routes(source, routes, bodies.functions_for("/app"), bodies.methods_for("/app"), resolver, "/app/main.go")
    params.size.should eq(routes.size)
    params.values.map(&.map(&.name)).uniq!.should eq([["real"]])
  end

  it "reads callbacks passed directly to an invoked helper" do
    request_keys(%(consume(func() { r.Cookie("real") })), preamble: "func consume(read func()) { read() }").should eq([{"real", "cookie"}])
  end

  it "reads a parenthesized immediately invoked closure" do
    request_keys(%((func() { r.Cookie("real") })())).should eq([{"real", "cookie"}])
  end

  it "keeps declarations inside stored closures out of outer lookups" do
    request_keys(%(var unused = func() { const key = "ghost"; _ = key }; _ = unused; r.Cookie(key)), preamble: %(const key = "real")).should eq([{"real", "cookie"}])
  end

  it "keeps a nested var closure from replacing an outer callable" do
    request_keys(%(read := func() { r.Cookie("real") }; if flag { var read = func() { r.Cookie("ghost") }; _ = read }; read())).should eq([{"real", "cookie"}])
  end

  it "keeps a nested parallel declaration from replacing an outer callable" do
    request_keys(%(read := func() { r.Cookie("real") }; if flag { n, read := 1, func() { r.Cookie("ghost") }; _ = n; _ = read }; read())).should eq([{"real", "cookie"}])
  end
end

private def registered_params(source)
  files = {"/app/routes.go" => source}
  bodies = Noir::GoCalleeExtractor::LazyPackageBodies.new(files)
  resolver = Noir::GoRequestParamExtractor::Resolver.new(bodies, files, {} of String => String)
  routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
  Noir::GoRequestParamExtractor.params_for_routes(source, routes, bodies.functions_for("/app"), bodies.methods_for("/app"), resolver, "/app/routes.go")
end

private def registered_handler_bytes(size)
  source = String.build do |io|
    io << "package app\nimport \"net/http\"\nfunc register() {\n"
    size.times { |i| io << "h#{i} := func(w http.ResponseWriter, r *http.Request) { r.Cookie(\"key#{i}\") }\n" }
    size.times { |i| io << "http.HandleFunc(\"POST /#{i}\", h#{i})\n" }
    io << "}\n"
  end
  files = {"/app/routes.go" => source}
  bodies = Noir::GoCalleeExtractor::LazyPackageBodies.new(files)
  resolver = Noir::GoRequestParamExtractor::Resolver.new(bodies, files, {} of String => String)
  routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(source)
  functions = bodies.functions_for("/app")
  methods = bodies.methods_for("/app")
  GC.collect
  before = GC.stats.total_bytes
  params = Noir::GoRequestParamExtractor.params_for_routes(source, routes, functions, methods, resolver, "/app/routes.go")
  allocated = GC.stats.total_bytes - before
  params.size.should eq(size)
  params.values.all? { |values| values.size == 1 }.should be_true
  allocated
end

describe "Go indexed handler bindings" do
  it "keeps a local handler separate from a shadowed package function" do
    source = <<-GO
      package app
      import "net/http"
      func handle(w http.ResponseWriter, r *http.Request) { r.Cookie("ghost") }
      func main() {
        handle := func(w http.ResponseWriter, r *http.Request) { r.Cookie("real") }
        http.HandleFunc("POST /local", handle)
      }
      GO
    registered_params(source).values.map(&.map(&.name)).should eq([["real"]])
  end

  it "follows immutable aliases of a package handler" do
    source = <<-GO
      package app
      import "net/http"
      func handle(w http.ResponseWriter, r *http.Request) { r.Cookie("real") }
      func main() { local := handle; http.HandleFunc("POST /local", local) }
      GO
    registered_params(source).values.map(&.map(&.name)).should eq([["real"]])
  end

  it "follows immutable aliases of a called closure" do
    request_keys(%(read := func() { r.Cookie("real") }; alias := read; alias())).should eq([{"real", "cookie"}])
  end

  it "does not add package-function reads beside a called local closure" do
    request_keys(%(read := func() { r.Cookie("real") }; read()), preamble: "func read(r *http.Request) { r.Cookie(\"ghost\") }").should eq([{"real", "cookie"}])
  end

  it "keeps allocation growth linear for many locally registered handlers" do
    small = large = UInt64::MAX
    3.times do
      small = {small, registered_handler_bytes(100)}.min
      large = {large, registered_handler_bytes(800)}.min
    end
    # Eight times the handlers previously allocated about sixty times as much.
    large.should be < small * 16
  end
end

describe "Go handler shadowing boundaries" do
  it "resolves a local handler inside an HTTP handler conversion" do
    source = <<-GO
      package app
      import "net/http"
      func main() {
        local := func(w http.ResponseWriter, r *http.Request) { r.Cookie("real") }
        http.Handle("POST /local", http.HandlerFunc(local))
      }
      GO
    registered_params(source).values.map(&.map(&.name)).should eq([["real"]])
  end

  it "follows a local alias that shadows a package handler" do
    source = <<-GO
      package app
      import "net/http"
      func handle(w http.ResponseWriter, r *http.Request) { r.Cookie("ghost") }
      func other(w http.ResponseWriter, r *http.Request) { r.Cookie("real") }
      func main() { handle := other; http.HandleFunc("POST /local", handle) }
      GO
    registered_params(source).values.map(&.map(&.name)).should eq([["real"]])
  end

  it "does not replace a handler parameter with a package function" do
    source = <<-GO
      package app
      import "net/http"
      func handle(w http.ResponseWriter, r *http.Request) { r.Cookie("ghost") }
      func register(handle http.HandlerFunc) { http.HandleFunc("POST /local", handle) }
      GO
    registered_params(source).should be_empty
  end

  it "does not replace an unresolved reassigned handler with a package function" do
    source = <<-GO
      package app
      import "net/http"
      func handle(w http.ResponseWriter, r *http.Request) { r.Cookie("ghost") }
      func register(first, second http.HandlerFunc) {
        handle := first; handle = second
        http.HandleFunc("POST /local", handle)
      }
      GO
    registered_params(source).should be_empty
  end
end

private def framework_binding_keys(text, framework, imports)
  path = "/app/handler.go"
  source = "package app\n#{imports}\nfunc main() {\n#{text}\n}"
  files = {path => source}
  bodies = Noir::GoCalleeExtractor::LazyPackageBodies.new(files)
  resolver = Noir::GoRequestParamExtractor::Resolver.new(bodies, files, {} of String => String, framework)
  Noir::GoRequestParamExtractor.binding_params(text.lines, path, "POST", resolver).map { |p| {p.name, p.param_type} }.sort!
end

describe "Go bound handler entry points" do
  it "reads a Gin literal supplied as the selected handler fragment" do
    text = %(func(c *gin.Context) { var body map[string]interface{}; _ = c.ShouldBindJSON(&body) })
    framework_binding_keys(text, "gin", %(import gin "github.com/gin-gonic/gin")).should eq([{"body", "json"}])
  end

  it "reads an Echo handler supplied as a local declaration fragment" do
    text = %(local := func(c echo.Context) error { var body map[string]interface{}; _ = c.Bind(&body); return nil })
    framework_binding_keys(text, "echo", %(import echo "github.com/labstack/echo/v4")).should eq([{"body", "json"}])
  end

  it "reads a Fiber binder in a selected local handler fragment" do
    text = %(save := func(ctx f.Ctx) error { var data struct { Title string `json:"title"` }; return ctx.Bind().JSON(&data) })
    framework_binding_keys(text, "fiber", %(import f "github.com/gofiber/fiber/v3")).should eq([{"title", "json"}])
  end

  it "does not visit a stored binder closure inside a selected handler" do
    text = %(func handle(c *gin.Context) { unused := func() { var body map[string]interface{}; _ = c.ShouldBindJSON(&body) }; _ = unused })
    framework_binding_keys(text, "gin", %(import gin "github.com/gin-gonic/gin")).should be_empty
  end

  it "reads a handler returned from a registered factory" do
    source = <<-GO
      package app
      import "net/http"
      import "encoding/json"
      func makeHandler() http.HandlerFunc {
        type request struct { Name string `json:"name"` }
        return func(w http.ResponseWriter, r *http.Request) {
          var input request
          _ = json.NewDecoder(r.Body).Decode(&input)
        }
      }
      func main() { http.HandleFunc("POST /factory", makeHandler()) }
      GO
    files = {"/app/factory.go" => source}
    bodies = Noir::GoCalleeExtractor::LazyPackageBodies.new(files)
    resolver = Noir::GoRequestParamExtractor::Resolver.new(bodies, files, {} of String => String)
    params = Noir::GoRequestParamExtractor.params_for_body(bodies.functions_for("/app")["makeHandler"], "POST", resolver)
    params.map { |p| {p.name, p.param_type} }.should eq([{"name", "json"}])
  end

  it "reads a locally bound handler returned from a registered factory" do
    source = <<-GO
      package app
      import "net/http"
      func makeHandler() http.HandlerFunc {
        local := func(w http.ResponseWriter, r *http.Request) { r.Cookie("real") }
        return local
      }
      func main() { http.HandleFunc("POST /factory", makeHandler()) }
      GO
    registered_params(source).values.map(&.map(&.name)).should eq([["real"]])
  end

  it "does not execute a helper's unused returned handler" do
    preamble = %(func makeHandler(r *http.Request) http.HandlerFunc { return func(w http.ResponseWriter, r *http.Request) { r.Cookie("ghost") } })
    request_keys("_ = makeHandler(r)", preamble: preamble).should be_empty
  end
end

describe "Go invoked handler callbacks" do
  it "follows only the selected callback in a returned serving closure" do
    preamble = <<-GO
      func selected(w http.ResponseWriter, r *http.Request) { r.Cookie("real") }
      func unused(w http.ResponseWriter, r *http.Request) { r.Cookie("ghost") }
      func apply(selected, unused http.HandlerFunc) http.HandlerFunc {
        return func(w http.ResponseWriter, r *http.Request) { selected(w, r) }
      }
      GO
    request_keys("apply(selected, unused)(w, r)", preamble: preamble).should eq([{"real", "cookie"}])
  end

  it "selects invoked callbacks by the serving method inside a returned closure" do
    preamble = <<-GO
      func selected(w http.ResponseWriter, r *http.Request) { r.Cookie("get") }
      func other(w http.ResponseWriter, r *http.Request) { r.Cookie("post") }
      func apply(selected, other http.HandlerFunc) http.HandlerFunc {
        return func(w http.ResponseWriter, r *http.Request) {
          if r.Method == "POST" { other(w, r); return }
          selected(w, r)
        }
      }
      GO
    request_keys("apply(selected, other)(w, r)", preamble: preamble).should eq([{"get", "cookie"}])
    request_keys("apply(selected, other)(w, r)", method: "POST", preamble: preamble).should eq([{"post", "cookie"}])
  end
end

describe "Go closure visit identity" do
  it "keeps equal-offset closures in separate helper parses distinct" do
    preamble = "func another(w http.ResponseWriter, r *http.Request) {\nread := func() { r.Cookie(\"real\") }; read()\n}"
    request_keys("read := func() { another(w, r) }; read()", preamble: preamble).should eq([{"real", "cookie"}])
  end
end

describe "Go request switch execution" do
  it "stops evaluating cases at the first definite match" do
    request_keys(<<-GO).should eq([{"choice", "header"}, {"selected", "cookie"}])
      switch r.Method {
      case r.Header.Get("choice"), "GET", r.Header.Get("later"):
        r.Cookie("selected")
      default:
        r.Cookie("other")
      }
      GO
  end

  it "follows a fallthrough to a returning default" do
    request_keys(%(switch { case r.Method == "GET": fallthrough; default: r.Cookie("hit"); return }; r.Cookie("skip"))).should eq([{"hit", "cookie"}])
  end

  it "keeps an assigned net/http key array" do
    request_keys(%(var keys []string; keys = []string{"known"}; for _, k := range keys { r.Cookie(k) })).should eq([{"known", "cookie"}])
  end
end

describe "Go switch exits" do
  it "does not credit reads after a direct break" do
    request_keys(%(switch { case r.Method == "GET": break; r.Cookie("unreachable") }; r.Cookie("tail"))).should eq([{"tail", "cookie"}])
  end

  it "keeps a break inside a nested loop local to the loop" do
    request_keys(%(switch { case r.Method == "GET": for { break }; return }; r.Cookie("unreachable"))).should be_empty
  end

  it "ignores a break in a branch ruled out by the method" do
    request_keys(%(switch { default: if r.Method == "POST" { break }; return }; r.Cookie("unreachable"))).should be_empty
  end
end

describe "Go multipart request reads" do
  it "keeps both multipart maps as form fields regardless of method" do
    request_keys(<<-GO).should eq([{"docs", "form"}, {"title", "form"}])
      _ = r.MultipartForm.File["docs"][0]
      _ = r.MultipartForm.Value["title"]
      GO
  end

  it "resolves aliases of the request, multipart form, and files" do
    request_keys(<<-GO, "POST").should eq([{"docs", "form"}])
      req := r
      form := (req.MultipartForm)
      files := form.File
      const key = "docs"
      _ = files[key]
      files = other
      _ = files["unrelated"]
      GO
  end

  it "rejects writes, non-request maps and methods on multipart maps" do
    request_keys(<<-GO).should be_empty
      r.MultipartForm.Value["generated"] = nil
      _ = x.MultipartForm.File["other"]
      _ = r.MultipartForm.Value.Get("wrong")
      GO
  end
end
