require "../../spec_helper"
require "../../../src/analyzer/analyzers/swift/vapor"
require "../../../src/analyzer/analyzers/swift/kitura"
require "../../../src/analyzer/analyzers/swift/hummingbird"

private def swift_binding_scan(analyzer : Analyzer, source : String) : Array(Endpoint)
  Dir.mkdir_p("tmp")
  path = File.tempname("swift_binding", ".swift", dir: "tmp")
  File.write(path, source)
  analyzer.analyze_file(path)
ensure
  File.delete(path) if path && File.exists?(path)
end

describe "Swift request and router bindings" do
  it "reads complete single keys without accepting partial expressions" do
    endpoints = swift_binding_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      let app = Application()
      app.get("keys") { req in
        let a = req.query[ /* key */ "한,글" ]
        let b = req.query["fake" + key]
        let c = req.headers[#"X-Token"#]
      }
      SWIFT
    endpoints.first.params.map(&.name).should eq(["한,글", "X-Token"])
  end

  it "matches member boundaries after whitespace and comments" do
    endpoints = swift_binding_scan(Analyzer::Swift::Kitura.new(create_test_options), <<-SWIFT)
      let router = Router()
      router.post("user") { request, response, next in
        let real = request /* owner */ .body.asJSON
        let fake = request.bodyguard
      }
      SWIFT
    endpoints.first.params.map(&.name).should eq(["body"])
  end

  it "follows immutable request aliases at their initialization site" do
    endpoints = swift_binding_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      let app = Application()
      app.get("search") { req in
        let incoming = req
        let copy = incoming
        let req = Client()
        log(req.query["outgoing"])
        return copy.query["term"]
      }
      SWIFT
    endpoints.first.params.map(&.name).should eq(["term"])
  end

  it "follows member aliases into typed getters and body decoders" do
    endpoints = swift_binding_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      let app = Application()
      app.post("alias") { req in
        let query = req.query
        let content = req.content
        let page = try query.get(Int.self, at: "page")
        let data = try content.decode(Data.self)
      }
      SWIFT
    endpoints.first.params.map { |p| {p.name, p.param_type} }.should eq([{"page", "query"}, {"body", "json"}])
  end

  it "reads Kitura subscripts through aliases without trusting response aliases" do
    endpoints = swift_binding_scan(Analyzer::Swift::Kitura.new(create_test_options), <<-SWIFT)
      let router = Router()
      router.get("user") { request, response, next in
        let cookies = request.cookies
        let headers = response.headers
        let params = request.queryParametersMultiValues
        let session = cookies["session"]
        let unexpected = headers["X-Other"]
        let types = params["type"]
      }
      SWIFT
    endpoints.first.params.map(&.name).should eq(["session", "type"])
  end

  it "resolves Hummingbird context and nested query aliases by parameter position" do
    endpoints = swift_binding_scan(Analyzer::Swift::Hummingbird.new(create_test_options), <<-SWIFT)
      let router = Router()
      router.get("items") { incoming, ctx in
        let url = incoming.uri
        let query = url /* params */ .queryParameters
        let path = ctx.parameters
        let wrong = incoming.parameters
        let id = try path.require("id")
        let ignored = wrong.get("fake")
        return query["q"]
      }
      SWIFT
    endpoints.first.params.map { |p| {p.name, p.param_type} }.should eq([{"id", "path"}, {"q", "query"}])
  end

  it "prevents alias leaks across handlers and local shadows" do
    endpoints = swift_binding_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      let app = Application()
      app.get("scope") { req in
        let copy = req
        do { let copy = client; log(copy.query["shadow"]) }
        values.map { copy in copy.query["nested"] }
        return copy.query["visible"]
      }
      app.get("other") { req in copy.query["external"] }
      SWIFT
    endpoints.map { |ep| ep.params.map(&.name) }.should eq([["visible"], [] of String])
  end

  it "supports typed request copies without inferring mutable aliases" do
    endpoints = swift_binding_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      let app = Application()
      app.get("typed") { req in
        let current: Vapor.Request = req
        var other = req
        other = client
        log(other.query["wrong"])
        return current.headers["X-Token"]
      }
      SWIFT
    endpoints.first.params.map(&.name).should eq(["X-Token"])
  end

  it "preserves explicit router annotations when a value comes from another file" do
    endpoints = swift_binding_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func configure() {
        let app: Application = shared
        app.get("health") {}
        let api: RoutesBuilder = app
        api.post("submit") {}
      }
      SWIFT
    endpoints.map(&.url).should eq(["/health", "/submit"])
  end

  it "separates field writes from equality checks" do
    endpoints = swift_binding_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      let app = Application()
      app.get("check") { req in
        req.headers["X-Set"] /* local */ = ["constant"]
        let same = req.headers["X-Read"] == ["a"]
        return req.query["page"] != nil
      }
      SWIFT
    endpoints.first.params.map(&.name).should eq(["X-Read", "page"])
  end

  it "reads named Vapor content keys without converting them to generic bodies" do
    endpoints = swift_binding_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      let app = Application()
      app.post("create") { req in
        let name = try req.content.get(String.self, at: "name")
        let ignored = try req.content.get(Int.self, at: key)
      }
      SWIFT
    endpoints.first.params.map { |p| {p.name, p.param_type} }.should eq([{"name", "json"}])
  end

  it "accepts single static coding key arrays only" do
    endpoints = swift_binding_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      let app = Application()
      app.post("create") { req in
        let email = try req.content.get(String.self, at: ["email"])
        let query = try req.query.get(Int.self, at: ["page"])
        let complex = try req.content.get(String.self, at: [dynamic])
      }
      SWIFT
    endpoints.first.params.map { |p| {p.name, p.param_type} }.should eq([{"email", "json"}, {"page", "query"}])
  end

  it "detects presence checks for incoming Vapor headers" do
    endpoints = swift_binding_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      let app = Application()
      app.get("presence") { req in
        let has = req.headers.contains(name: "X-Trace")
        let other = client.headers.contains(name: "Fake")
      }
      SWIFT
    endpoints.first.params.map(&.name).should eq(["X-Trace"])
  end

  it "maps Vapor authorization accessors to one incoming header" do
    endpoints = swift_binding_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      let app = Application()
      app.get("auth") { req in
        let bearer = req.headers.bearerAuthorization?.token
        let basic = req.headers.basicAuthorization?.username
      }
      app.get("write") { req in req.headers.bearerAuthorization = token }
      SWIFT
    endpoints.map { |ep| ep.params.map(&.name) }.should eq([["Authorization"], [] of String])
  end

  it "keeps conditional and preflight field constants confined to headers" do
    endpoints = swift_binding_scan(Analyzer::Swift::Hummingbird.new(create_test_options), <<-SWIFT)
      let router = Router()
      router.get("headers") { req, ctx in
        let match = req.headers[.ifMatch]
        let method = req.headers[.accessControlRequestMethod]
        let ignored = req.uri.queryParameters[.ifRange]
      }
      SWIFT
    endpoints.first.params.map(&.name).should eq(["If-Match", "Access-Control-Request-Method"])
  end

  it "keeps endpoint fields independent when a handler registers multiple verbs" do
    endpoints = swift_binding_scan(Analyzer::Swift::Hummingbird.new(create_test_options), <<-SWIFT)
      let router = Router()
      router.on("items", method: [.GET, .POST]) { request, context in
        let query = request.uri.queryParameters
        return query["page"]
      }
      SWIFT
    endpoints.map { |ep| {ep.method, ep.params.map(&.name)} }.should eq([{"GET", ["page"]}, {"POST", ["page"]}])
  end

  it "reuses named handler fields without leaking path parameters between routes" do
    endpoints = swift_binding_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      func show(_ req: Request) { log(req.query["q"]) }
      func routes(_ app: Application) {
        app.get("items", ":id", use: show)
        app.get("list", use: show)
      }
      SWIFT
    endpoints.map { |ep| ep.params.map(&.name) }.should eq([["id", "q"], ["q"]])
  end

  it "ignores qualified lookalikes of aliased request containers" do
    endpoints = swift_binding_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      let app = Application()
      app.get("input") { req in
        let params = req.query
        let a = client?.params["fake"]
        let b = object . params["other"]
        let c = client?. params["qualified"]
        return params["real"]
      }
      SWIFT
    endpoints.first.params.map(&.name).should eq(["real"])
  end

  it "rejects aliases beyond the bounded lookup without losing later reads" do
    endpoints = swift_binding_scan(Analyzer::Swift::Vapor.new(create_test_options), <<-SWIFT)
      let app = Application()
      app.get("input") { req in
        let a0 = req
        #{(1..35).map { |i| "let a#{i} = a#{i - 1}" }.join("; ")}
        log(a35.query["deep"])
        return req.query["real"]
      }
      SWIFT
    endpoints.first.params.map(&.name).should eq(["real"])
  end
end
