require "../../spec_helper"
require "../../../src/analyzer/analyzers/swift/hummingbird"

describe "swift hummingbird analyzer" do
  it "tracks grouped route prefixes and named handlers" do
    options = create_test_options
    options["include_callee"] = YAML::Any.new(true)
    instance = Analyzer::Swift::Hummingbird.new(options)

    temp_dir = File.tempname("swift_hummingbird_test")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "routes.swift")

    File.write(temp_file, <<-SWIFT)
      import Hummingbird

      func createUser(
          _ request: Request,
          context: BasicRequestContext
      ) async throws -> User {
          let id = try context.parameters.require("id", as: String.self)
          let payload = try await request.decode(as: CreateUser.self, context: context)
          return try await UserService.create(id, payload)
      }

      func routes(_ router: Router<BasicRequestContext>) {
          router.group("api") { api in
              api.post("users/:id", use: createUser)
          }

          let admin = router.group("admin")
          admin.get("reports") { request, context async throws in
              let token = request.headers["Authorization"]
              return try await ReportService.list(token)
          }
      }
      SWIFT

    endpoints = instance.analyze_file(temp_file)
    create_endpoint = endpoints.find { |e| e.method == "POST" && e.url == "/api/users/:id" }
    report_endpoint = endpoints.find { |e| e.method == "GET" && e.url == "/admin/reports" }

    create_endpoint.should_not be_nil
    report_endpoint.should_not be_nil

    if create_endpoint
      create_endpoint.params.map { |p| {p.name, p.param_type} }.should contain({"id", "path"})
      create_endpoint.params.map { |p| {p.name, p.param_type} }.should contain({"body", "json"})
      create_endpoint.callees.map(&.name).should contain("UserService.create")
    end

    if report_endpoint
      report_endpoint.params.map { |p| {p.name, p.param_type} }.should contain({"Authorization", "header"})
      report_endpoint.callees.map(&.name).should contain("ReportService.list")
    end
  ensure
    File.delete(temp_file) if temp_file && File.exists?(temp_file)
    Dir.delete(temp_dir) if temp_dir && Dir.exists?(temp_dir)
  end

  it "does not read one-line closure string literals as route segments" do
    options = create_test_options
    instance = Analyzer::Swift::Hummingbird.new(options)

    temp_dir = File.tempname("swift_hummingbird_inline_test")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "routes.swift")

    File.write(temp_file, <<-SWIFT)
      import Hummingbird

      func routes(_ router: Router<BasicRequestContext>) {
          router.get("hello") { request, context in Foo.make(request, "bar") }
          router.group("api") { api in api.get("status") { request, context in Foo.make(request, "baz") } }
      }
      SWIFT

    endpoints = instance.analyze_file(temp_file)
    endpoints.map(&.url).should contain("/hello")
    endpoints.map(&.url).should contain("/api/status")
    endpoints.map(&.url).should_not contain("/hello/bar")
    endpoints.map(&.url).should_not contain("/api/baz/status")
  ensure
    File.delete(temp_file) if temp_file && File.exists?(temp_file)
    Dir.delete(temp_dir) if temp_dir && Dir.exists?(temp_dir)
  end

  it "ignores look-alike calls on non-router receivers" do
    options = create_test_options
    instance = Analyzer::Swift::Hummingbird.new(options)

    temp_dir = File.tempname("swift_hummingbird_receiver_test")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "routes.swift")

    File.write(temp_file, <<-SWIFT)
      import Hummingbird

      func routes(_ router: Router<BasicRequestContext>) {
          let level = environment.get("LOG_LEVEL")
          let token = sessionStorage.get(key: "session")
          _ = try await repository.delete(id: identifier)
          _ = try await database.schema("todos").delete()

          router.get("ping") { _, _ in "pong" }
      }
      SWIFT

    endpoints = instance.analyze_file(temp_file)
    endpoints.map(&.url).should eq(["/ping"])
    endpoints.map(&.method).should eq(["GET"])
  ensure
    File.delete(temp_file) if temp_file && File.exists?(temp_file)
    Dir.delete(temp_dir) if temp_dir && Dir.exists?(temp_dir)
  end

  it "resolves fluent builder chains, .on, head and ws verbs" do
    options = create_test_options
    instance = Analyzer::Swift::Hummingbird.new(options)

    temp_dir = File.tempname("swift_hummingbird_chain_test")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "routes.swift")

    File.write(temp_file, <<-SWIFT)
      import Hummingbird

      func routes(_ router: Router<BasicRequestContext>) {
          router.group("api")
              .get("items", use: listItems)
              .post("items", use: createItems)

          router.on("legacy", method: .GET) { _, _ in "ok" }
          router.head("health") { _, _ in .ok }
          router.ws("live") { _, _ in .upgrade([:]) }
      }
      SWIFT

    endpoints = instance.analyze_file(temp_file)
    pairs = endpoints.map { |e| {e.method, e.url} }
    pairs.should contain({"GET", "/api/items"})
    pairs.should contain({"POST", "/api/items"})
    pairs.should contain({"GET", "/legacy"})
    pairs.should contain({"HEAD", "/health"})
    pairs.should contain({"GET", "/live"})
  ensure
    File.delete(temp_file) if temp_file && File.exists?(temp_file)
    Dir.delete(temp_dir) if temp_dir && Dir.exists?(temp_dir)
  end

  it "expands every .on method without reading methods from path text" do
    instance = Analyzer::Swift::Hummingbird.new(create_test_options)

    temp_dir = File.tempname("swift_hummingbird_on_methods_test")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "routes.swift")

    File.write(temp_file, <<-SWIFT)
      import Hummingbird

      func routes(_ router: Router<BasicRequestContext>) {
          router.on("/.DELETE", method: [.GET, .POST]) { _, _ in .ok }
      }
      SWIFT

    instance.analyze_file(temp_file).map { |e| {e.method, e.url} }.sort!.should eq([
      {"GET", "/.DELETE"},
      {"POST", "/.DELETE"},
    ])
  ensure
    File.delete(temp_file) if temp_file && File.exists?(temp_file)
    Dir.delete(temp_dir) if temp_dir && Dir.exists?(temp_dir)
  end

  it "keeps comments with quotes out of route arguments" do
    instance = Analyzer::Swift::Hummingbird.new(create_test_options)

    temp_dir = File.tempname("swift_hummingbird_comment_quotes_test")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "routes.swift")

    File.write(temp_file, <<-SWIFT)
      import Hummingbird

      func routes(_ router: Router<BasicRequestContext>) {
          router.get(/* "fake" */ "real") { _, _ in .ok }
      }
      SWIFT

    instance.analyze_file(temp_file).map { |e| "#{e.method} #{e.url}" }.should eq(["GET /real"])
  ensure
    File.delete(temp_file) if temp_file && File.exists?(temp_file)
    Dir.delete(temp_dir) if temp_dir && Dir.exists?(temp_dir)
  end

  it "collects multiple params of each kind from a single line" do
    instance = Analyzer::Swift::Hummingbird.new(create_test_options)

    temp_dir = File.tempname("swift_hummingbird_multiple_params_test")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "routes.swift")

    File.write(temp_file, <<-SWIFT)
      import Hummingbird

      func routes(_ router: Router<BasicRequestContext>) {
          router.get("search") { request, context in
              let q = request.uri.queryParameters.get("q"); let page = request.uri.queryParameters.get("page")
              let a = request.headers["X-A"]; let b = request.headers["X-B"]
              let id = context.parameters.get("id"); let slug = context.parameters.get("slug")
              return "ok"
          }
      }
      SWIFT

    endpoint = instance.analyze_file(temp_file).first
    endpoint.should_not be_nil
    endpoint.not_nil!.params.map { |p| {p.name, p.param_type} }.sort!.should eq([
      {"X-A", "header"}, {"X-B", "header"}, {"id", "path"},
      {"page", "query"}, {"q", "query"}, {"slug", "path"},
    ])
  ensure
    File.delete(temp_file) if temp_file && File.exists?(temp_file)
    Dir.delete(temp_dir) if temp_dir && Dir.exists?(temp_dir)
  end

  it "finds request params after long route handlers" do
    instance = Analyzer::Swift::Hummingbird.new(create_test_options)
    temp_dir = File.tempname("swift_hummingbird_late_param_test")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "routes.swift")
    padding = (1..25).map { |index| "let value#{index} = #{index}" }.join('\n')

    File.write(temp_file, <<-SWIFT)
      import Hummingbird

      func routes(_ router: Router<BasicRequestContext>) {
          router.get("late") { request, context in
              #{padding}
              let value = request.uri.queryParameters.get("late")
              return .ok
          }
      }
      SWIFT

    instance.analyze_file(temp_file).first.not_nil!.params.map(&.name).should eq(["late"])
  ensure
    File.delete(temp_file) if temp_file && File.exists?(temp_file)
    Dir.delete(temp_dir) if temp_dir && Dir.exists?(temp_dir)
  end

  it "ignores request reads inside string literals" do
    instance = Analyzer::Swift::Hummingbird.new(create_test_options)

    temp_dir = File.tempname("swift_hummingbird_string_param_test")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "routes.swift")

    File.write(temp_file, <<-SWIFT)
      import Hummingbird

      func routes(_ router: Router<BasicRequestContext>) {
          router.get("search") { request, context in
              let example = "request.uri.queryParameters.get(\\"fake\\")"
              let real = request.uri.queryParameters.get("real")
              return "ok"
          }
      }
      SWIFT

    endpoint = instance.analyze_file(temp_file).first
    endpoint.should_not be_nil
    endpoint.not_nil!.params.map(&.name).should eq(["real"])
  ensure
    File.delete(temp_file) if temp_file && File.exists?(temp_file)
    Dir.delete(temp_dir) if temp_dir && Dir.exists?(temp_dir)
  end
end
