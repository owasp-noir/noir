require "spec"
require "../../../src/models/logger"
require "../../../src/miniparsers/kotlin_route_extractor_ts"

private alias FluxRoutes = Noir::TreeSitterKotlinRouteExtractor

private def flux_routes(body : String)
  FluxRoutes.extract_routes("fun api(h: Handler) = coRouter {\n#{body}\n}")
end

private def flux_paths(body : String)
  flux_routes(body).map(&.path)
end

describe "Kotlin WebFlux registration boundaries" do
  it "keeps adjacent registrations on one line" do
    flux_paths(%(GET("/a", h::a); POST("/b", h::b))).should eq(["/a", "/b"])
  end

  it "joins a path and handler across lines" do
    routes = flux_routes("GET(\n  \"/users\",\n  h::users\n)")
    routes.map { |r| {r.path, r.handler_reference, r.line} }.should eq([{"/users", "h::users", 1}])
  end

  it "handles comments between call tokens" do
    flux_paths(%(GET /* verb */ (/* path */ "/ok", h::ok))).should eq(["/ok"])
  end

  it "does not register calls on downstream receivers" do
    flux_paths(%(client.GET("/private", h::handler))).should be_empty
  end

  it "ignores predicate construction without registration" do
    flux_paths(%(val predicate = GET("/example"))).should be_empty
  end

  it "does not descend into a registered handler" do
    body = "GET(\"/in\") {\n client.POST(\"/out\")\n}"
    flux_paths(body).should eq(["/in"])
  end

  it "rejects routes inside a filter callback" do
    flux_paths("filter { req, next ->\n GET(\"/private\", h::x)\n}").should be_empty
  end

  it "does not use text in examples as a live verb" do
    flux_paths(%(val docs = """GET("/old")"""; POST("/live", h::save))).should eq(["/live"])
  end

  it "ignores a local helper declaration" do
    flux_paths("fun unused() {\n GET(\"/old\", h::a)\n}").should be_empty
  end

  it "distinguishes two complete router blocks" do
    source = %(fun api(h: H) { router { GET("/a", h::a) }; coRouter { POST("/b", h::b) } })
    FluxRoutes.extract_routes(source).map(&.path).should eq(["/a", "/b"])
  end

  it "ignores unrelated router methods" do
    source = %(fun other() = client.router { GET("/no", h::a) })
    FluxRoutes.extract_routes(source).should be_empty
  end

  it "accepts a router lambda passed inside parentheses" do
    source = %(fun api(h: H) = router({ GET("/inside", h::a) }))
    FluxRoutes.extract_routes(source).map(&.path).should eq(["/inside"])
  end

  it "visits both arms of conditional registrations" do
    flux_paths(%(if (enabled) { GET("/a", h::a) } else { GET("/b", h::b) })).should eq(["/a", "/b"])
  end
end

describe "Kotlin WebFlux path expressions" do
  it "folds constant path segments" do
    flux_paths(%(GET("/v1" + "/users", h::users))).should eq(["/v1/users"])
  end

  it "does not publish the static part of a dynamic path" do
    flux_paths(%(GET("/v1/" + runtime(), h::users))).should be_empty
  end

  it "rejects an unresolved template" do
    flux_paths(%(GET("/items/$suffix", h::users))).should be_empty
  end

  it "resolves qualified project constants" do
    source = %(fun api(h: H) = router { GET(Paths.USERS, h::users) })
    FluxRoutes.extract_routes(source, {"Paths.USERS" => "/users"}).map(&.path).should eq(["/users"])
  end

  it "uses a file constant in a template" do
    source = "const val BASE = \"/api\"\nfun api(h: H) = router { GET(\"$BASE/users\", h::users) }"
    FluxRoutes.extract_routes(source).map(&.path).should eq(["/api/users"])
  end

  it "does not substitute a shadowed path" do
    source = "const val BASE = \"/api\"\nfun api(h: H, BASE: String) = router { GET(\"$BASE/users\", h::users) }"
    FluxRoutes.extract_routes(source).should be_empty
  end

  it "preserves raw string delimiters as syntax" do
    flux_paths(%(GET("""/raw""", h::a))).should eq(["/raw"])
  end

  it "unwraps parentheses around a path" do
    flux_paths(%(GET(("/a"), h::a))).should eq(["/a"])
  end

  it "keeps both nested prefixes on a single line" do
    flux_paths(%("/api".nest { "/v2".nest { GET("/items", h::list) } })).should eq(["/api/v2/items"])
  end

  it "restores the parent prefix after a sibling nest" do
    flux_paths(%("/a".nest { GET("/one", h::a) }; "/b".nest { GET("/two", h::b) })).should eq(["/a/one", "/b/two"])
  end

  it "skips an unresolved nest without leaking to root" do
    flux_paths("unknown.nest { GET(\"/no\", h::a) }\nGET(\"/yes\", h::b)").should eq(["/yes"])
  end

  it "composes a multi-line predicate with a path" do
    flux_paths("(accept(JSON) and\n path(\"/v2\")).nest { GET(\"/books\", h::books) }").should eq(["/v2/books"])
  end

  it "does not pick one side of alternative paths" do
    flux_paths(%((path("/a") or path("/b")).nest { GET("/x", h::x) })).should be_empty
  end

  it "keeps a pathless verb under its enclosing path" do
    flux_paths(%("/account".nest { GET(h::get) })).should eq(["/account"])
  end

  it "uses predicate paths on verbs" do
    flux_paths(%(GET(path("/one") and accept(JSON), h::get))).should eq(["/one"])
  end
end

describe "Kotlin WebFlux handler ownership" do
  it "scopes receiver types to each function" do
    source = "fun a(h: First) = coRouter { GET(\"/a\", h::a) }\nfun b(h: Second) = coRouter { GET(\"/b\", h::b) }"
    FluxRoutes.extract_routes(source).map(&.class_name).should eq(["First", "Second"])
  end

  it "resolves a qualified type following an annotated argument" do
    source = %(fun a(@Qualifier("x") h: example.Users) = coRouter { GET("/a", h::a) })
    FluxRoutes.extract_routes(source).map(&.class_name).should eq(["Users"])
  end

  it "gives a method parameter precedence over a constructor field" do
    source = "class Api(val h: Base) {\nfun a(h: Local) = router { GET(\"/a\", h::a) }\n}"
    FluxRoutes.extract_routes(source).map(&.class_name).should eq(["Local"])
  end

  it "ignores commented argument types" do
    source = "// fun other(h: Wrong)\nfun a(h: Right) = router { GET(\"/a\", h::a) }"
    FluxRoutes.extract_routes(source).map(&.class_name).should eq(["Right"])
  end

  it "records unqualified callable references" do
    flux_routes(%(GET("/a", ::show))).map(&.handler_reference).should eq(["::show"])
  end

  it "keeps a reference on the next line" do
    flux_routes("GET(\"/a\",\n h::show)").map(&.handler_reference).should eq(["h::show"])
  end

  it "does not take a sibling reference for an inline handler" do
    flux_routes(%(GET("/a") { audit.run() }; GET("/b", h::b))).first.handler_reference.should be_nil
  end

  it "reports the callee's own line in multi-line handlers" do
    calls = flux_routes("GET(\"/a\") {\n audit.record()\n}").first.inline_callees
    calls.should eq([{name: "audit.record", line: 3}])
  end

  it "does not invent callees from string examples" do
    calls = flux_routes(%(GET("/a") { log("ghost.call()") })).first.inline_callees
    calls.map(&.[:name]).should eq(["log"])
  end
end

private def flux_inputs(body : String)
  source = "fun api() = router {\n#{body}\n}"
  params = [] of Tuple(String, String, String)
  fields = {"Item" => [Noir::TreeSitterKotlinParameterExtractor::FieldInfo.new("label", "public", true, "")]}
  Noir::TreeSitter.parse_kotlin(source) do |root|
    FluxRoutes.extract_routes_from(root, source, include_inline_callees: false).each do |route|
      route.inline_callees.should be_empty
      span = route.inline_span.should_not be_nil
      inputs = Noir::TreeSitterKotlinParameterExtractor.extract_server_request_parameters_from_lambda(
        root, span, source, route.verb, fields, {"Keys.ID" => "id"}, {"TOKEN" => "X-Token"})
      inputs.each { |input| params << {route.path, input.name, input.param_type} }
    end
  end
  params.sort
end

describe "Kotlin WebFlux inline inputs" do
  it "reads implicit query parameters" do
    flux_inputs(%(GET("/x") { it.queryParam("page") })).should eq([{"/x", "page", "query"}])
  end

  it "tracks a named receiver and aliases" do
    flux_inputs(%(GET("/x") { req -> val h = req.headers(); h.firstHeader("X") })).should eq([{"/x", "X", "header"}])
  end

  it "keeps same-line lambdas isolated" do
    flux_inputs(%(GET("/a") { it.param("x") }; GET("/b") { it.cookies()["sid"] })).should eq([{"/a", "x", "query"}, {"/b", "sid", "cookie"}])
  end

  it "excludes a nested lambda's implicit receiver" do
    flux_inputs(%(GET("/a") { rows.map { it.param("no") }; it.param("yes") })).should eq([{"/a", "yes", "query"}])
  end

  it "does not bind it for an explicit parameter" do
    flux_inputs(%(GET("/x") { req -> it.param("bad"); req.param("id") })).should eq([{"/x", "id", "query"}])
  end

  it "expands request bodies only on supported verbs" do
    flux_inputs(%(GET("/a") { it.awaitBody<Item>() }; POST("/a") { it.awaitBody<Item>() })).should eq([{"/a", "label", "json"}])
  end

  it "resolves project and file keys" do
    flux_inputs(%(GET("/x") { it.header(TOKEN); it.queryParam(Keys.ID) })).should eq([{"/x", "X-Token", "header"}, {"/x", "id", "query"}])
  end

  it "keeps byte offsets valid after non-ASCII text" do
    flux_inputs(%(GET("/목록", { it.queryParam("검색") }))).should eq([{"/목록", "검색", "query"}])
  end
end

describe "Kotlin WebFlux review cases" do
  it "accepts the fully qualified Spring DSL" do
    source = %(fun routes(h: H) = org.springframework.web.reactive.function.server.coRouter { GET("/a", h::a) })
    FluxRoutes.extract_routes(source).map(&.path).should eq(["/a"])
  end

  it "accepts an explicit DSL receiver" do
    flux_paths(%(this.GET("/x", h::x))).should eq(["/x"])
  end

  it "orders named pattern arguments before handlers" do
    flux_paths(%(GET(f = h::x, pattern = "/x"))).should eq(["/x"])
  end

  it "uses the handler rather than a predicate reference" do
    flux_routes(%(GET("/x", ::check, h::x))).map(&.handler_reference).should eq(["h::x"])
  end

  it "keeps a trailing handler when a predicate contains a reference" do
    flux_routes(%(GET("/x", ::check) { response() })).first.handler_reference.should be_nil
  end

  it "keeps direct handler aliases local to the nest" do
    body = %("/a".nest { val other = h; GET("/x", other::x) }; GET("/b", other::x))
    flux_routes(body).map(&.class_name).should eq(["Handler", ""])
  end

  it "combines a predicate through dot syntax" do
    flux_paths(%(path("/v1").and(accept(JSON)).nest { GET("/x", h::x) })).should eq(["/v1/x"])
  end

  it "keeps the span of a mounted RouterFunctions lambda" do
    source = %(fun api() = RouterFunctions.route().GET("/x") { it.param("q") }.build())
    FluxRoutes.extract_routes(source).first.inline_span.should_not be_nil
  end

  it "does not substitute a function local in a router path" do
    source = <<-KT
      const val BASE = "/api"
      fun routes(h: H) {
          val BASE = load()
          return router { GET("$BASE/items", h::list) }
      }
      KT
    FluxRoutes.extract_routes(source).should be_empty
  end
end

describe "Kotlin inline callee boundaries" do
  it "keeps enum entries and ignores ordinary properties" do
    calls = flux_routes(%(GET("/x") { val options = Role.entries; val user = session.current; audit.write(options, user) })).first.inline_callees
    calls.map(&.[:name]).should eq(["Role.entries", "audit.write"])
  end

  it "keeps comments out of a qualified callee" do
    calls = flux_routes(%(GET("/x") { audit /* note */ .record() })).first.inline_callees
    calls.map(&.[:name]).should eq(["audit.record"])
  end
end
