require "spec"
require "../../../src/miniparsers/go_named_handler"
require "../../../src/miniparsers/go_request_param_extractor"

private def storage_handler(source, others = Hash(String, String).new)
  path = "app/routes.go"
  routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
  scope = Noir::GoNamedHandler.scope(others.merge({path => source}))
  named = Noir::GoNamedHandler.new(source, path, routes, scope)
  {named, routes}
end

describe "Go named handler storage" do
  it "claims unrelated declarations without reading them into inline routes" do
    source = <<-GO
      package app
      func register() { r.GET("/items", func(c *gin.Context){}) }

      func unrelated(c *gin.Context) {
        c.Query("ghost")
      }
      GO
    named, routes = storage_handler(source)
    named.local_reads?.should be_false
    source.each_line.with_index do |line, row|
      named.claim?(row, line).should eq(row >= 3)
    end
    named.bind(routes.first, Endpoint.new("/items", "GET"))
    named.each_attribution { |_, _| fail("unexpected attribution") }
  end

  it "keeps sparse declarations before and after the registration and ignores gaps" do
    source = <<-GO
      package app
      func first(c *gin.Context) {
        c.Query("first")
      }

      func register() { r.GET("/first", first); r.POST("/last", last) }
      func noise() {}

      func last(c *gin.Context) {
        c.Query("last")
      }
      GO
    named, routes = storage_handler(source)
    named.local_reads?.should be_true
    # The attribution API does not require a sequential cursor.
    [5, 4, 7, 11, -1].each { |row| named.claim?(row, "").should be_false }
    [8, 9, 10, 1, 2, 3, 6].each { |row| named.claim?(row, source.lines[row]).should be_true }
    routes.each { |r| named.bind(r, Endpoint.new(r.path, r.verb)) }
    seen = Hash(String, Array(String)).new
    named.each_bound_body { |_, lines, eps| seen[eps.first.url] = lines }
    seen["/first"].should eq(source.lines[1..3])
    seen["/last"].should eq(source.lines[8..10])
  end

  it "preserves method priority when two declarations meet on a line" do
    source = <<-GO
      package app
      type App struct{}
      func (a App) List() {
      }; func next() {
      }
      func register() { a := App{}; r.GET("/list", a.List); r.GET("/next", next) }
      GO
    named, routes = storage_handler(source)
    source.each_line.with_index { |line, row| named.claim?(row, line) }
    routes.each { |r| named.bind(r, Endpoint.new(r.path, r.verb)) }
    seen = [] of String
    named.each_attribution { |line, ep| seen << ep.url if line.starts_with?("};") }
    seen.should eq(["/list"])
  end

  it "replays a sibling handler and reads one-hop helpers only in the full pass" do
    source = %(package app\nfunc register() { r.GET("/items", list) })
    other = <<-GO
      package app
      func list(c *gin.Context) {
        // r.GET("/ghost", h)
        read(c)
      }
      func read(c *gin.Context) { c.Query("page") }
      GO
    named, routes = storage_handler(source, {"app/list.go" => other})
    named.local_reads?.should be_false
    named.bind(routes.first, Endpoint.new("/items", "GET"))
    2.times do
      lines = [] of String
      named.each_bound_body do |file, body, _|
        file.should eq("app/list.go")
        lines.concat(body)
      end
      lines.join.should contain("page")
      lines.join.should_not contain("ghost")
      direct = [] of String
      named.each_bound_body(direct_only: true) { |_, body, _| direct.concat(body) }
      direct.join.should contain("read(c)")
      direct.join.should_not contain("page")
    end
  end

  it "keeps local closure rows across blank lines, CRLF and a reused name" do
    source = <<-GO
      package app
      func before() {
        h := func() {}
      }
      func register() {

        h := func() {}
        r.GET("/local", h)
      }
      GO
    named, routes = storage_handler(source.gsub("\n", "\r\n"))
    named.handler_for(routes.first).try(&.line).should eq(7)
  end

  it "does not allocate a row map or line buffer for a long unused function" do
    source = "package app\nfunc register() { r.GET(\"/a\", handler) }\nfunc unused() {\n" +
             ("\n" * 50000) + "}\nfunc handler() {}"
    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
    Noir::GoNamedHandler.new(source, "routes.go", routes)
    before = GC.stats.total_bytes
    named = Noir::GoNamedHandler.new(source, "routes.go", routes)
    50000.times { |i| named.claim?(i + 3, "") }
    allocated = GC.stats.total_bytes - before
    named.claim?(50003, "}").should be_true
    allocated.should be < 1_000_000
  end

  it "keeps bindings reachable through a helper in a different file" do
    files = {
      "app/entry.go" => "package app\nfunc run(c *gin.Context) { read(c) }",
      "app/body.go"  => "package app\nfunc read(c *gin.Context) { c.ShouldBindJSON(&data) }",
    }
    Noir::GoRequestParamExtractor.binding_helpers(files).should eq(Set{"read", "run"})
    files["app/body_test.go"] = files.delete("app/body.go").not_nil!
    Noir::GoRequestParamExtractor.binding_helpers(files).should eq(Set(String).new)
  end
end

describe "Go request package membership" do
  it "preserves sibling order without importing test files or adjacent packages" do
    files = {
      "app/main.go"         => "package app",
      "app/b.go"            => "package app; const B = 2",
      "app/ignored_test.go" => "package app; const Hidden = 3",
      "app2/routes.go"      => "package app2",
      "app/a.go"            => "package app; const A = 1",
    }
    scope = Noir::GoNamedHandler.scope(files)
    resolver = Noir::GoRequestParamExtractor::Resolver.new(scope.bodies, files, scope.import_dirs, "gin", scope.structs)
    resolver.sibling_sources("app", "app/main.go").should eq([files["app/b.go"], files["app/a.go"]])
    resolver.sibling_sources("missing", "app/main.go").should be_empty
  end

  it "shares a package index only within the same file inventory" do
    files = {"src/main.go" => "package p", "src/a.go" => "package p; const A = 1"}
    scope = Noir::GoNamedHandler.scope(files)
    scope.structs.package_paths(files).should be(scope.structs.package_paths(files))
    other = {"src/main.go" => "package p", "src/b.go" => "package p; const B = 2"}
    resolver = Noir::GoRequestParamExtractor::Resolver.new(scope.bodies, other, scope.import_dirs, "echo", scope.structs)
    resolver.sibling_sources("src", "src/main.go").should eq([other["src/b.go"]])
    scope.structs.package_paths(files)["src"].should eq(files.keys)
  end
end
