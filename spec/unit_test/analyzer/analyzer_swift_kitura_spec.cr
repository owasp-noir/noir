require "../../spec_helper"
require "../../../src/analyzer/analyzers/swift/kitura"

describe "swift kitura analyzer" do
  it "extracts params from named route handlers without callee mode" do
    options = create_test_options
    instance = Analyzer::Swift::Kitura.new(options)

    temp_dir = File.tempname("swift_kitura_test")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "routes.swift")

    File.write(temp_file, <<-SWIFT)
      import Kitura

      func createUser(request: RouterRequest, response: RouterResponse, next: @escaping () -> Void) throws {
          let id = request.parameters["id"]
          let expand = request.queryParameters["expand"]
          let auth = request.headers["Authorization"]
          let payload = try request.read(as: User.self)
          try response.send(payload).end()
          next()
      }

      let router = Router()
      router.post("/users/:id", handler: createUser)
      SWIFT

    endpoint = instance.analyze_file(temp_file).find { |e| e.method == "POST" && e.url == "/users/:id" }
    endpoint.should_not be_nil

    if endpoint
      endpoint.params.map { |p| {p.name, p.param_type} }.should contain({"id", "path"})
      endpoint.params.map { |p| {p.name, p.param_type} }.should contain({"expand", "query"})
      endpoint.params.map { |p| {p.name, p.param_type} }.should contain({"Authorization", "header"})
      endpoint.params.map { |p| {p.name, p.param_type} }.should contain({"body", "json"})
    end
  ensure
    File.delete(temp_file) if temp_file && File.exists?(temp_file)
    Dir.delete(temp_dir) if temp_dir && Dir.exists?(temp_dir)
  end

  it "does not leak params from later functions into a named-handler route" do
    instance = Analyzer::Swift::Kitura.new(create_test_options)

    temp_dir = File.tempname("swift_kitura_leak_test")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "routes.swift")

    File.write(temp_file, <<-SWIFT)
      import Kitura

      let router = Router()
      router.get("/ping", handler: ping)
      router.get("/live") { request, response, next in
          let q = request.queryParameters["live"]
          next()
      }
      func ping(request: RouterRequest, response: RouterResponse, next: @escaping () -> Void) { next() }
      func unrelated(request: RouterRequest, response: RouterResponse, next: @escaping () -> Void) {
          let q = request.queryParameters["leak"]
          next()
      }
      struct Handlers {
          func register(router: Router) {
              router.post("/self", handler: self.unrelated)
          }
          func unrelated(request: RouterRequest, response: RouterResponse, next: @escaping () -> Void) {
              let q = request.queryParameters["owned"]
              next()
          }
          static func qualified(request: RouterRequest, response: RouterResponse, next: @escaping () -> Void) {
              let q = request.queryParameters["qualified"]
              next()
          }
      }
      router.post("/qualified", handler: Handlers.qualified)
      SWIFT

    params = instance.analyze_file(temp_file).to_h { |e| {e.url, e.params.map(&.name)} }
    params["/ping"].should eq([] of String)
    params["/live"].should eq(["live"])
    params["/self"].should eq(["owned"])
    params["/qualified"].should eq(["qualified"])
  ensure
    File.delete(temp_file) if temp_file && File.exists?(temp_file)
    Dir.delete(temp_dir) if temp_dir && Dir.exists?(temp_dir)
  end

  it "ignores commented-out routes" do
    instance = Analyzer::Swift::Kitura.new(create_test_options)

    temp_dir = File.tempname("swift_kitura_comment_test")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "routes.swift")

    File.write(temp_file, <<-SWIFT)
      import Kitura

      let router = Router()
      router.get("/live") { request, response, next in next() }
      // router.get("/old-removed") { request, response, next in next() }
      /*
      router.post("/block") { request, response, next in next() }
      */
      SWIFT

    instance.analyze_file(temp_file).map { |e| "#{e.method} #{e.url}" }.should eq(["GET /live"])
  ensure
    File.delete(temp_file) if temp_file && File.exists?(temp_file)
    Dir.delete(temp_dir) if temp_dir && Dir.exists?(temp_dir)
  end

  it "keeps comments with quotes out of route arguments" do
    instance = Analyzer::Swift::Kitura.new(create_test_options)

    temp_dir = File.tempname("swift_kitura_comment_quotes_test")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "routes.swift")

    File.write(temp_file, <<-SWIFT)
      import Kitura

      let router = Router()
      router.get(/* "fake" */ "/real") { request, response, next in next() }
      SWIFT

    instance.analyze_file(temp_file).map { |e| "#{e.method} #{e.url}" }.should eq(["GET /real"])
  ensure
    File.delete(temp_file) if temp_file && File.exists?(temp_file)
    Dir.delete(temp_dir) if temp_dir && Dir.exists?(temp_dir)
  end

  it "reads route calls with nested path punctuation and multiline arguments" do
    instance = Analyzer::Swift::Kitura.new(create_test_options)

    temp_dir = File.tempname("swift_kitura_multiline_test")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "routes.swift")

    File.write(temp_file, <<-SWIFT)
      import Kitura

      let router = Router()
      router.get("/items/(active,archived)") { request, response, next in next() }
      router.post(
          "/users/:id",
          handler: createUser
      )
      SWIFT

    pairs = instance.analyze_file(temp_file).map { |e| {e.method, e.url} }
    pairs.should contain({"GET", "/items/(active,archived)"})
    pairs.should contain({"POST", "/users/:id"})
  ensure
    File.delete(temp_file) if temp_file && File.exists?(temp_file)
    Dir.delete(temp_dir) if temp_dir && Dir.exists?(temp_dir)
  end

  it "recognizes the additional HTTP route verbs" do
    instance = Analyzer::Swift::Kitura.new(create_test_options)

    temp_dir = File.tempname("swift_kitura_http_verbs_test")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "routes.swift")

    File.write(temp_file, <<-SWIFT)
      import Kitura

      let router = Router()
      router.head("/health") { request, response, next in next() }
      router.options("/items") { request, response, next in next() }
      SWIFT

    instance.analyze_file(temp_file).map { |e| {e.method, e.url} }.sort!.should eq([
      {"HEAD", "/health"},
      {"OPTIONS", "/items"},
    ])
  ensure
    File.delete(temp_file) if temp_file && File.exists?(temp_file)
    Dir.delete(temp_dir) if temp_dir && Dir.exists?(temp_dir)
  end

  it "expands all routes into standard HTTP methods" do
    instance = Analyzer::Swift::Kitura.new(create_test_options)

    temp_dir = File.tempname("swift_kitura_all_verbs_test")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "routes.swift")

    File.write(temp_file, <<-SWIFT)
      import Kitura

      let router = Router()
      router.all("/wildcard") { request, response, next in next() }
      SWIFT

    instance.analyze_file(temp_file).map(&.method).should eq([
      "GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "HEAD",
    ])
  ensure
    File.delete(temp_file) if temp_file && File.exists?(temp_file)
    Dir.delete(temp_dir) if temp_dir && Dir.exists?(temp_dir)
  end

  it "keeps every path parameter read on one line" do
    instance = Analyzer::Swift::Kitura.new(create_test_options)

    temp_dir = File.tempname("swift_kitura_multiple_params_test")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "routes.swift")

    File.write(temp_file, <<-SWIFT)
      import Kitura

      let router = Router()
      router.get("/items/:id") { request, response, next in
          let id = request.parameters["id"]; let slug = request.parameters["slug"]
          next()
      }
      SWIFT

    endpoint = instance.analyze_file(temp_file).first
    endpoint.should_not be_nil
    endpoint.not_nil!.params.map(&.name).sort!.should eq(["id", "slug"])
  ensure
    File.delete(temp_file) if temp_file && File.exists?(temp_file)
    Dir.delete(temp_dir) if temp_dir && Dir.exists?(temp_dir)
  end

  it "finds request params after long route handlers" do
    instance = Analyzer::Swift::Kitura.new(create_test_options)
    temp_dir = File.tempname("swift_kitura_late_param_test")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "routes.swift")
    padding = (1..25).map { |index| "let value#{index} = #{index}" }.join('\n')

    File.write(temp_file, <<-SWIFT)
      import Kitura

      let router = Router()
      router.get("/late") { request, response, next in
          #{padding}
          let value = request.queryParameters["late"]
          next()
      }
      SWIFT

    instance.analyze_file(temp_file).first.not_nil!.params.map(&.name).should eq(["late"])
  ensure
    File.delete(temp_file) if temp_file && File.exists?(temp_file)
    Dir.delete(temp_dir) if temp_dir && Dir.exists?(temp_dir)
  end

  it "ignores request reads inside strings and comments" do
    instance = Analyzer::Swift::Kitura.new(create_test_options)

    temp_dir = File.tempname("swift_kitura_fake_param_test")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "routes.swift")

    File.write(temp_file, <<-SWIFT)
      import Kitura

      let router = Router()
      router.get("/params") { request, response, next in
          let example = "request.queryParameters[\\"fake\\"]"
          /* let commented = request.headers["X-Fake"] */
          let real = request.queryParameters["real"]
          next()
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
