require "../../spec_helper"
require "../../../src/analyzer/analyzers/swift/vapor"
require "../../../src/analyzer/analyzers/swift/kitura"
require "../../../src/analyzer/analyzers/swift/hummingbird"

private def swift_resolution_scan(analyzer : Analyzer, source : String) : Array(Endpoint)
  Dir.mkdir_p("tmp")
  path = File.tempname("swift_resolution", ".swift", dir: "tmp")
  File.write(path, source)
  analyzer.analyze_file(path)
ensure
  File.delete(path) if path && File.exists?(path)
end

describe "Swift route resolution" do
  it "shares argument spans for method, path and handler selection" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) {
        app.on(.POST, /* first */ #"a,b"#, "메뉴", body: .collect(maxSize: "2mb"), use: { req in req.query["q"] })
      }
      SWIFT
    endpoints.map { |ep| {ep.url, ep.params.map(&.name)} }.should eq([{"/a,b/메뉴", ["q"]}])
  end

  it "keeps qualified constructors in their own framework" do
    source = <<-SWIFT
      Vapor.Application().get("vapor") {}
      Kitura.Router().get("kitura") {}
      Hummingbird.Router().get("hummingbird") {}
      SWIFT
    swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), source).map(&.url).should eq(["/vapor"])
    swift_resolution_scan(Analyzer::Swift::Kitura.new(create_test_options), source).map(&.url).should eq(["/kitura"])
    swift_resolution_scan(Analyzer::Swift::Hummingbird.new(create_test_options), source).map(&.url).should eq(["/hummingbird"])
  end

  it "limits the routes property to Vapor" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Kitura.new(create_test_options), <<-SWIFT)
      let router = Kitura.Router()
      router.routes.get("fake")
      router.get("ok") {}
      SWIFT
    endpoints.map(&.url).should eq(["/ok"])
  end

  it "ignores router annotations in default strings" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func load(_ label: String = "client: Application") { client.get("fake") }
      func routes(_ app: Application) { app.get("ok") {} }
      SWIFT
    endpoints.map(&.url).should eq(["/ok"])
  end

  it "distinguishes router types from router instances" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func load(_ app: Application.Type) { app.get("fake") }
      func routes(_ app: Vapor.Application) { app.get("ok") {} }
      SWIFT
    endpoints.map(&.url).should eq(["/ok"])
  end

  it "decodes Vapor constant and named parameter components" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) {
        app.get(.constant("users"), PathComponent.parameter(#"uid"#)) {}
        app.get(.parameter(dynamic)) {}
        app.get(.constant("x" + suffix)) {}
      }
      SWIFT
    endpoints.map { |ep| {ep.url, ep.params.map(&.name)} }.should eq([{"/users/:uid", ["uid"]}])
  end

  it "preserves the distinction between single and trailing wildcards" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) {
        app.get("docs", .anything, "file") {}
        app.get("assets", PathComponent.catchall) {}
      }
      SWIFT
    endpoints.map(&.url).should eq(["/docs/*/file", "/assets/**"])
  end

  it "decodes pathComponents on literals without inventing dynamic paths" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) {
        app.get("users/:id".pathComponents) {}
        app.get(SiteURL.docs.pathComponents) {}
        app.get(selected.pathComponents) {}
        app.get(makePath().pathComponents) {}
      }
      SWIFT
    endpoints.map(&.url).should eq(["/users/:id", "/SiteURL.docs"])
  end

  it "rejects arbitrary member expressions as static paths" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) {
        app.get(.dynamic(foo)) {}
        app.get(.constant("a") + suffix) {}
        app.get(.fragment(.logo)) {}
      }
      SWIFT
    endpoints.map(&.url).should eq(["/.fragment(.logo)"])
  end

  it "reads complete arrays of Vapor path components" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) {
        app.on(.GET, ["users", .parameter("id")], use: show)
        app.grouped(["api", "v2"]).get(["a,b", "ok"]) {}
        app.get(["partial", dynamic]) {}
        app.get([]) {}
      }
      SWIFT
    endpoints.map(&.url).should eq(["/users/:id", "/api/v2/a,b/ok", "/"])
  end

  it "binds Vapor Application extensions without matching nested types" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      extension Vapor.Application { func routes() { self.get("self") {}; get("bare") {} } }
      extension Vapor.Application.Storage { func routes() { get("fake") {} } }
      SWIFT
    endpoints.map(&.url).should eq(["/self", "/bare"])
  end

  it "keeps executable interpolation while ignoring string and regex field examples" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      let app = Application()
      app.get("safe") { req in
        let text = #"req.query["fake"]"#
        let pattern = /req.query["regex"]/
        let real = "매개 \\(req /* separator */ .query["ok"])"
      }
      SWIFT
    endpoints.first.params.map(&.name).should eq(["ok"])
  end

  it "maps known HTTP field constants without guessing custom keys" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Hummingbird.new(create_test_options), <<-SWIFT)
      let router = Router()
      router.get("fields") { req, _ in
        let a = req.headers[.authorization]
        let b = req.headers[HTTPField.Name.contentType]
        let c = req.headers[.customField]
        let d = req.headers[settings.userAgent]
        let e = req.uri.queryParameters[.authorization]
      }
      SWIFT
    endpoints.first.params.map(&.name).should eq(["Authorization", "Content-Type"])
  end

  it "captures required Vapor parameters with type conversions" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      let app = Application()
      app.get("files") { req in
        let id = try req.parameters.require("id", as: UUID.self)
        let other = client.parameters.require("fake")
      }
      SWIFT
    endpoints.first.params.map { |p| {p.name, p.param_type} }.should eq([{"id", "path"}])
  end

  it "recognizes required Hummingbird query fields only on requests" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Hummingbird.new(create_test_options), <<-SWIFT)
      let router = Router()
      router.get("query") { req, ctx in
        let page = try req.uri.queryParameters.require("page", as: Int.self)
        let wrong = ctx.uri.queryParameters.require("fake")
      }
      SWIFT
    endpoints.first.params.map { |p| {p.name, p.param_type} }.should eq([{"page", "query"}])
  end

  it "reads repeated Kitura query parameters" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Kitura.new(create_test_options), <<-SWIFT)
      let router = Router()
      router.get("/list") { request, response, next in
        let tags = request.queryParametersMultiValues["tag"]
        let ignored = response.queryParametersMultiValues["other"]
        next()
      }
      SWIFT
    endpoints.first.params.map { |p| {p.name, p.param_type} }.should eq([{"tag", "query"}])
  end

  it "reads repeated Hummingbird query values with and without conversion" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Hummingbird.new(create_test_options), <<-SWIFT)
      let router = Router()
      router.get("items") { req, ctx in
        let tags = req.uri.queryParameters.getAll("tag")
        let ids = try req.uri.queryParameters.requireAll("id", as: Int.self)
        let other = ctx.uri.queryParameters.getAll("fake")
      }
      SWIFT
    endpoints.first.params.map(&.name).should eq(["tag", "id"])
  end

  it "preserves Hummingbird middleware builder results" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Hummingbird.new(create_test_options), <<-SWIFT)
      let router = Router()
      let api = router.group("api").addMiddleware { Auth() }
      api.get("profile") {}
      router.addMiddleware { Log() }.post("events") {}
      router.addMiddleware(other).get("fake") {}
      SWIFT
    endpoints.map(&.url).should eq(["/api/profile", "/events"])
  end

  it "resolves explicit self on the owner instead of local names" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      struct Service {
        let app = Application()
        func boot(app: Client) { self.app.get("member") {}; app.get("client") }
      }
      struct Other {
        func boot(app: Application) { self.app.get("fake"); app.get("local") {} }
      }
      SWIFT
    endpoints.map(&.url).should eq(["/member", "/local"])
  end

  it "does not inherit router extension methods into nested types" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      extension RoutesBuilder {
        struct Client {
          func fetch() { self.get("fake"); get("also-fake") }
        }
        func boot() { get("real") {} }
      }
      SWIFT
    endpoints.map(&.url).should eq(["/real"])
  end

  it "ignores discarded group parameters and shadowed implicit names" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) {
        app.group("items") { _ in _.get("fake") {} }
        app.group("api") { $0.get("ok") {} }
      }
      SWIFT
    endpoints.map(&.url).should eq(["/api/ok"])
  end

  it "keeps shorthand group routers out of nested closures" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      let app = Application()
      app.group("v1") {
        $0.get("ok") { req in items.map { $0.get("fake") } }
        $0.post("also") {}
      }
      SWIFT
    endpoints.map(&.url).should eq(["/v1/ok", "/v1/also"])
  end

  it "accepts explicit self routes in a Vapor application extension" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      extension Application {
        func boot() { self.routes.get("ok") {} }
      }
      SWIFT
    endpoints.map(&.url).should eq(["/ok"])
  end

  it "propagates immutable aliases in source order across grouped routes" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) {
        let api = app.grouped("api")
        let routes = api
        let copy = routes
        copy.get("one") {}
        do { let routes = client; routes.get("fake") }
        routes.post("two") {}
        let direct = app.routes
        direct.get("root") {}
      }
      SWIFT
    endpoints.map(&.url).should eq(["/api/one", "/api/two", "/root"])
  end

  it "ignores implicit router lookalikes in typed default expressions" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func load(_ value: String = defaultLabel(client: Application.self)) { client.get("fake") }
      func other(_ config: (app: Application, value: Int)) { app.get("fake-nested") }
      func routes(_ app: Application) { app.get("ok") {} }
      SWIFT
    endpoints.map(&.url).should eq(["/ok"])
  end

  it "keeps optional bindings local to their success branch" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      let app = Application()
      app.get("scope") { req in
        if let req = client.request {
          let a = req.query["fake"]
        }
        return req.query["real"]
      }
      SWIFT
    endpoints.first.params.map(&.name).should eq(["real"])
  end

  it "keeps loop variables out of request fields" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      let app = Application()
      app.get("loop") { req in
        for req in client.requests { log(req.query["fake"]) }
        return req.query["real"]
      }
      SWIFT
    endpoints.first.params.map(&.name).should eq(["real"])
  end

  it "reads comments in typed router bindings" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Kitura.new(create_test_options), <<-SWIFT)
      let router /* alias */ : Kitura.Router
      router.get("ok") {}
      SWIFT
    endpoints.map(&.url).should eq(["/ok"])
  end

  it "does not treat unresolved path constructors as group middleware" do
    endpoints = swift_resolution_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func routes(_ app: Application) {
        app.grouped(PathComponent.parameter(dynamicName)).get("unresolved") {}
        app.grouped(PathComponent.constant("x" + suffix)).get("partial") {}
        app.grouped(RoutingKit.PathComponent.constant("v2")).get("known") {}
        app.grouped(User.guardMiddleware()).get("safe") {}
      }
      SWIFT
    endpoints.map(&.url).should eq(["/v2/known", "/safe"])
  end
end
