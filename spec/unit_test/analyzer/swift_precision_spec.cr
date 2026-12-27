require "../../spec_helper"
require "../../../src/analyzer/analyzers/swift/vapor"
require "../../../src/analyzer/analyzers/swift/kitura"
require "../../../src/analyzer/analyzers/swift/hummingbird"

private def swift_precision_scan(analyzer : Analyzer, source : String) : Array(Endpoint)
  Dir.mkdir_p("tmp")
  path = File.tempname("swift_precision", ".swift", dir: "tmp")
  File.write(path, source)
  analyzer.analyze_file(path)
ensure
  File.delete(path) if path && File.exists?(path)
end

describe "Swift route precision" do
  it "does not bind incoming request names inside capture-list expressions" do
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      let req = OutgoingRequest()
      func routes(_ app: Application) {
        app.get("capture") { [value = req.query["capture"]] req in
          return req.query["real"]
        }
      }
      SWIFT
    endpoints.first.params.map(&.name).should eq(["real"])
  end

  it "reads attributed handler signatures without attributing annotations as callees" do
    options = create_test_options
    options["include_callee"] = YAML::Any.new(true)
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(options), <<-SWIFT)
      func routes(_ app: Application) {
        app.get("sendable") { @Sendable [weak app] (incoming: Request) async throws -> String in
          let q = incoming.query["q"]
          return Service.run(q)
        }
        app.get("actor") { @MainActor (incoming: Request) -> String in
          return Service.run(incoming.query["q"])
        }
      }
      SWIFT
    endpoints.size.should eq(2)
    endpoints.each do |endpoint|
      endpoint.params.map(&.name).should eq(["q"])
      endpoint.callees.map(&.name).should eq(["Service.run"])
    end
  end

  it "keeps incoming reads in a shadowing variable's multiline initializer" do
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) {
        app.get("initializer") { req in
          let req = Client(
            req.query["initializer"]
          )
          return req.query["shadow"]
        }
      }
      SWIFT
    endpoints.first.params.map(&.name).should eq(["initializer"])
  end

  it "recognizes asynchronous app factories and explicitly typed router factories" do
    vapor = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func configure() async throws {
        let app = try await Application.make(.detect())
        app.get("async") { req in "ok" }
        let qualified = try await Vapor.Application.make(.detect())
        qualified.get("qualified") { req in "ok" }
        let typed: any Vapor.RoutesBuilder = makeRoutes()
        typed.get("typed") { req in "ok" }
      }
      SWIFT
    vapor.map(&.url).should eq(["/async", "/qualified", "/typed"])
    hummingbird = swift_precision_scan(Analyzer::Swift::Hummingbird.new(create_test_options), <<-SWIFT)
      let router: Hummingbird.Router<BasicRequestContext> = makeRouter()
      router.get("typed") { request, context in "ok" }
      SWIFT
    hummingbird.map(&.url).should eq(["/typed"])
    kitura = swift_precision_scan(Analyzer::Swift::Kitura.new(create_test_options), <<-SWIFT)
      let router: Kitura.Router = makeRouter()
      router.get("typed") { request, response, next in next() }
      SWIFT
    kitura.map(&.url).should eq(["/typed"])
  end

  it "expires request shadows in nested closures and local blocks" do
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) {
        app.get("named") { req in
          let a = req.query["before"]
          values.map { req in req.query["closure-shadow"] }
          do { let req = Client(); let q = req.query["local-shadow"] }
          let b = req.query["after"]
          return "ok"
        }
        app.get("implicit") {
          values.map { $0.query["implicit-shadow"] }
          return $0.query["real"]
        }
      }
      SWIFT
    endpoints.map { |ep| {ep.url, ep.params.map(&.name)} }.should eq([
      {"/named", ["before", "after"]}, {"/implicit", ["real"]},
    ])
  end

  it "reads inline handler arguments with Unicode and labels" do
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) {
        app.get("한글", use: /* handler */ { incoming in incoming.query["q"] })
        app.webSocket("socket", onUpgrade: { incoming, socket in
          let token = incoming.headers["X-Token"]
          socket.send("ready")
        })
      }
      SWIFT
    endpoints.map { |ep| {ep.url, ep.params.map(&.name)} }.should eq([
      {"/한글", ["q"]}, {"/socket", ["X-Token"]},
    ])
  end

  it "binds renamed Hummingbird context parameters with typed reads" do
    endpoints = swift_precision_scan(Analyzer::Swift::Hummingbird.new(create_test_options), <<-SWIFT)
      let router = Router()
      router.get("users/:id") { incoming, ctx in
        let id = ctx.parameters.require("id", as: UUID.self)
        let slug = ctx.parameters.get("slug", as: String.self)
        let q = incoming.uri.queryParameters.get("q")
        return "ok"
      }
      SWIFT
    endpoints.first.params.map { |p| {p.name, p.param_type} }.sort!.should eq([
      {"id", "path"}, {"slug", "path"}, {"q", "query"},
    ].sort)
  end

  it "does not read fields from similarly named or qualified receivers" do
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) {
        app.get("fake") { req in
          let a = otherreq.query["wrong"]
          let b = service.req.headers["X-Wrong"]
          return "req.query[\\"example\\"]"
        }
      }
      SWIFT
    endpoints.first.params.should be_empty
  end

  it "requires an exact incoming receiver and accessor for request bodies" do
    cases = [
      {Analyzer::Swift::Vapor.new(create_test_options), %q(let router = Router(); router.post("fake") { req in otherreq.content.decode(Data.self) }; router.post("real") { incoming in incoming.content.decode(Data.self) })},
      {Analyzer::Swift::Kitura.new(create_test_options), %q(let router = Router(); router.post("fake") { request, response, next in let x = request.readiness; next() }; router.post("real") { incoming, response, next in let x = incoming.body; next() })},
      {Analyzer::Swift::Hummingbird.new(create_test_options), %q(let router = Router(); router.post("fake") { request, context in otherrequest.decode(Data.self) }; router.post("real") { incoming, context in incoming.decode(Data.self) })},
    ]
    cases.each do |analyzer, source|
      endpoints = swift_precision_scan(analyzer, source)
      endpoints.map(&.url).should eq(["/fake", "/real"])
      endpoints.first.params.should be_empty
      endpoints.last.params.map { |p| {p.name, p.param_type} }.should eq([{"body", "json"}])
    end
  end

  it "reads multiline typed query and header lookups" do
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) {
        app.get("typed") { incoming in
          let q = try incoming /* receiver */ .query.get(
            String.self,
            at: #"q"#
          )
          let token = incoming.headers.first(name: "X-Token")
          let id = incoming.parameters.get("id", as: UUID.self)
          return "ok"
        }
      }
      SWIFT
    endpoints.first.params.map { |p| {p.name, p.param_type} }.sort!.should eq([
      {"q", "query"}, {"X-Token", "header"}, {"id", "path"},
    ].sort)
  end

  it "binds renamed and implicit request parameters across frameworks" do
    cases = [
      {Analyzer::Swift::Vapor.new(create_test_options), %q(let router = Router(); router.get("q") { incoming in incoming.query["q"] }; router.get("implicit") { $0.query["q"] })},
      {Analyzer::Swift::Kitura.new(create_test_options), %q(let router = Router(); router.get("q") { incoming, response, next in incoming.queryParameters["q"]; next() })},
      {Analyzer::Swift::Hummingbird.new(create_test_options), %q(let router = Router(); router.get("q") { incoming, context in incoming.uri.queryParameters["q"] })},
    ]
    cases.each do |analyzer, source|
      endpoints = swift_precision_scan(analyzer, source)
      endpoints.should_not be_empty
      endpoints.each { |ep| ep.params.map { |p| {p.name, p.param_type} }.should eq([{"q", "query"}]) }
    end
  end

  it "binds the local name of a named handler's request argument" do
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func show(_ incoming: Request) { incoming.query["q"] }
      func routes(_ app: Application) { app.get("q", use: show) }
      SWIFT
    endpoints.first.params.map(&.name).should eq(["q"])
  end

  it "keeps named handlers inside their lexical function" do
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func show(req: Request) { req.query["global"] }
      func routes(_ app: Application) {
        func show(req: Request) { req.query["local"] }
        app.get("local", use: show)
      }
      func other(_ app: Application) { app.get("global", use: show) }
      SWIFT
    endpoints.map { |ep| {ep.url, ep.params.map(&.name)} }.should eq([
      {"/local", ["local"]}, {"/global", ["global"]},
    ])
  end

  it "does not propagate unresolved groups or unknown fluent calls" do
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) {
        app.group(dynamicPath) { group in group.get("fake") { req in "ok" } }
        app.grouped(dynamicPath).get("fake-chain") { req in "ok" }
        app.unrelated("other").get("fake-result") { req in "ok" }
        Application().get("real") { req in "ok" }
      }
      SWIFT
    endpoints.map(&.url).should eq(["/real"])
  end

  it "binds typed group closure parameters after capture lists" do
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) {
        app.group("api") { [weak app] (group: RoutesBuilder) in
          group.get("items") { req in "ok" }
        }
      }
      SWIFT
    endpoints.map(&.url).should eq(["/api/items"])
  end

  it "requires the complete router receiver rather than a matching suffix" do
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      let app = Application()
      service.app.get("fake") { req in "fake" }
      app.get("real") { req in "ok" }
      SWIFT
    endpoints.map(&.url).should eq(["/real"])
  end
  it "keeps router parameters inside their declaring function" do
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) { app.get("real") { req in "ok" } }
      func fetch(_ app: HTTPClient) { app.get("fake") }
      SWIFT
    endpoints.map(&.url).should eq(["/real"])
  end
  it "keeps self router bindings inside router extensions" do
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      extension RoutesBuilder { func routes() { self.get("real") { req in "ok" } } }
      struct Client { func fetch() { self.get("fake") } }
      SWIFT
    endpoints.map(&.url).should eq(["/real"])
  end
  it "expires a router shadow at the end of its scope" do
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) {
        do { let app = HTTPClient(); app.get("fake") }
        app.get("real") { req in "ok" }
      }
      SWIFT
    endpoints.map(&.url).should eq(["/real"])
  end
  it "reads all explicit Vapor HTTP methods through structured arguments" do
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) {
        app.on(/* method */ .TRACE, "trace") { req in "ok" }
        app.on(.CONNECT /* comment */, "tunnel") { req in "ok" }
      }
      SWIFT
    endpoints.map { |ep| {ep.method, ep.url} }.should eq([{"TRACE", "/trace"}, {"CONNECT", "/tunnel"}])
  end
  it "discovers Vapor WebSocket upgrade endpoints" do
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) {
        app.webSocket("live") { req, socket in socket.send("ready") }
      }
      SWIFT
    endpoints.map { |ep| {ep.method, ep.url} }.should eq([{"GET", "/live"}])
  end
  it "preserves apostrophes and decoded escapes in Vapor paths" do
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), %q(func routes(_ app: Application) { app.get("it's", "a\u{62}") { req in "ok" } }))
    endpoints.map(&.url).should eq(["/it's/ab"])
  end
  it "reads raw Kitura path literals without truncating quotes" do
    endpoints = swift_precision_scan(Analyzer::Swift::Kitura.new(create_test_options), %q(let router = Router(); router.get(#"/it's/"quoted""#) { request, response, next in next() }))
    endpoints.map(&.url).should eq([%q(/it's/"quoted")])
  end
  it "reads raw Hummingbird path literals and normalizes placeholders" do
    endpoints = swift_precision_scan(Analyzer::Swift::Hummingbird.new(create_test_options), %q(let router = Router(); router.get(#"/it's/{id}"#) { request, context in "ok" }))
    endpoints.map(&.url).should eq(["/it's/:id"])
  end
  it "does not invent static routes from dynamic path expressions" do
    analyzers = [Analyzer::Swift::Vapor.new(create_test_options), Analyzer::Swift::Kitura.new(create_test_options), Analyzer::Swift::Hummingbird.new(create_test_options)]
    analyzers.each do |analyzer|
      endpoints = swift_precision_scan(analyzer, %q(let router = Router(); router.get("prefix" + suffix) { request in "ok" }; router.get(dynamicPath) { request in "ok" }; router.get("real") { request in "ok" }))
      endpoints.map(&.url).should eq(["/real"])
    end
  end
  it "accepts only complete Hummingbird HTTP method values" do
    endpoints = swift_precision_scan(Analyzer::Swift::Hummingbird.new(create_test_options), <<-SWIFT)
      let router = Router()
      router.on("fake", method: options.GET) { _, _ in "ok" }
      router.on("real", method: [.GET, .POST]) { _, _ in "ok" }
      SWIFT
    endpoints.map { |ep| {ep.method, ep.url} }.should eq([{"GET", "/real"}, {"POST", "/real"}])
  end
  it "resolves self handlers against the route's enclosing controller" do
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      struct First {
        func show(req: Request) { req.query["wrong"] }
      }
      struct Second {
        func show(req: Request) { req.query["right"] }
        func boot(routes: RoutesBuilder) { routes.get("ok", use: self.show) }
      }
      SWIFT
    endpoints.first.params.map(&.name).should eq(["right"])
  end
  it "does not resolve an unknown qualified handler to an unrelated method" do
    endpoints = swift_precision_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func show(req: Request) { req.query["wrong"] }
      func routes(_ app: Application) { app.get("ok", use: Missing.show) }
      SWIFT
    endpoints.first.params.should be_empty
  end
  it "preserves Hummingbird middleware chains with exact API labels" do
    endpoints = swift_precision_scan(Analyzer::Swift::Hummingbird.new(create_test_options), <<-SWIFT)
      let router = Router()
      router.add(middleware: AuthMiddleware()).get("root")
      let api = router.group("api").add(middleware: AuthMiddleware())
      api.get("users")
      let other = router.add(middleware: AuthMiddleware()).group("v2")
      other.get("items")
      router.add(service: Client()).get("fake-label")
      router.unrelated(middleware: AuthMiddleware()).get("fake-method")
      service.router.add(middleware: AuthMiddleware()).get("fake-receiver")
      SWIFT
    endpoints.map(&.url).should eq(["/root", "/api/users", "/v2/items"])
  end

  it "invalidates assigned router chains after unknown results" do
    cases = [
      {Analyzer::Swift::Vapor.new(create_test_options), %q(let router = Router(); let fake = router.grouped("unknown").unrelated(); fake.get("fake"); let constructed = Router().unrelated(); constructed.get("fake-constructor"); router.get("real") { req in "ok" }), ["/real"]},
      {Analyzer::Swift::Kitura.new(create_test_options), %q(let constructed = Router().unrelated(); constructed.get("fake-constructor"); let router = Router(); router.get("real") { request, response, next in next() }), ["/real"]},
      {Analyzer::Swift::Hummingbird.new(create_test_options), %q(let router = Router(); let fake = router.group("unknown").unrelated(); fake.get("fake"); let constructed = Router().unrelated(); constructed.get("fake-constructor"); let registered = router.group("registered").get("first") { _, _ in "ok" }.unrelated(); registered.get("fake-after-verb"); router.get("real") { _, _ in "ok" }), ["/registered/first", "/real"]},
    ]
    cases.each do |analyzer, source, expected|
      swift_precision_scan(analyzer, source).map(&.url).should eq(expected)
    end
  end
end
