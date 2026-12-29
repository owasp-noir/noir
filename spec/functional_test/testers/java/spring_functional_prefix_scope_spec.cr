require "../../func_spec.cr"

# Spring functional routes (#4141): a predicate-only verb such as
# `.GET(accept(JSON), h)` or `.GET(h("x"))` serves its enclosing
# `path(...)` / `nest(...)` prefix, and `builder.path(r.base(), ...)` inside
# a loop over a literal table registers one prefix per element. A prefix
# supplied by a literal helper argument resolves at each call. A prefix
# that cannot be evaluated (a table from a method call
# or a stream pipeline, a parameter that shadows a same-named field table)
# keeps the route unprefixed and marks it unresolved; a pattern-less verb
# under it, or under no prefix at all, is not reported.
expected_endpoints = [
  Endpoint.new("/local/한글", "GET", [Param.new("term", "", "query")]),
  Endpoint.new("/local/one", "GET", [Param.new("first", "", "query")]),
  Endpoint.new("/local/two", "GET", [Param.new("second", "", "query")]),
  Endpoint.new("/documented", "GET"),
  Endpoint.new("/documented", "POST"),
  Endpoint.new("/catalog/{sku}", "GET", [Param.new("sku", "", "path")]),
  Endpoint.new("/catalog", "GET"),
  Endpoint.new("/catalog", "POST"),
  Endpoint.new("/books/{slug}", "GET", [Param.new("slug", "", "path")]),
  Endpoint.new("/music/{slug}", "GET", [Param.new("slug", "", "path")]),
  Endpoint.new("/ping", "GET"),
  Endpoint.new("/east/stores/{store}", "GET", [Param.new("store", "", "path")]),
  Endpoint.new("/west/stores/{store}", "GET", [Param.new("store", "", "path")]),
  Endpoint.new("/north/racks/{rack}", "GET", [Param.new("rack", "", "path")]),
  Endpoint.new("/south/racks/{rack}", "GET", [Param.new("rack", "", "path")]),
  Endpoint.new("/north", "GET"),
  Endpoint.new("/south", "GET"),
  Endpoint.new("/red/first/{id}", "GET", [Param.new("id", "", "path")]),
  Endpoint.new("/blue/second/{id}", "GET", [Param.new("id", "", "path")]),
  Endpoint.new("/blue", "GET"),
  Endpoint.new("/loaded/{id}", "GET", [Param.new("id", "", "path")]),
  Endpoint.new("/mapped/{id}", "GET", [Param.new("id", "", "path")]),
  Endpoint.new("/left/items/{item}", "GET", [Param.new("item", "", "path")]),
  Endpoint.new("/right/items/{item}", "GET", [Param.new("item", "", "path")]),
  Endpoint.new("/left", "GET"),
  Endpoint.new("/right", "GET"),
  Endpoint.new("/pages/{page}", "GET", [Param.new("page", "", "path")]),
  Endpoint.new("/filters", "GET"),
  Endpoint.new("/filters", "POST"),
  Endpoint.new("/filters", "PUT"),
  Endpoint.new("/filters", "DELETE"),
  Endpoint.new("/outer/mid/inner/{leaf}", "GET", [Param.new("leaf", "", "path")]),
  Endpoint.new("/outer/mid", "GET"),
  Endpoint.new("/tree/{node}", "GET", [Param.new("node", "", "path")]),
  Endpoint.new("/tree", "GET"),
  Endpoint.new("/supply/{batch}", "GET", [Param.new("batch", "", "path")]),
  Endpoint.new("/supply", "GET"),
  Endpoint.new("/s/{id}", "GET", [Param.new("id", "", "path")]),
  Endpoint.new("/m/{id}", "GET", [Param.new("id", "", "path")]),
  Endpoint.new("/one/x/{id}", "GET", [Param.new("id", "", "path")]),
  Endpoint.new("/one", "POST"),
  Endpoint.new("/one", "PUT"),
  Endpoint.new("/guarded", "DELETE", [Param.new("force", "", "query")]),
  Endpoint.new("/{gid}", "GET", [Param.new("gid", "", "path")]),
  Endpoint.new("/zz", "GET"),
]

tester = FunctionalTester.new("fixtures/java/spring_functional_prefix_scope/", {
  :techs     => 1,
  :endpoints => expected_endpoints.size,
}, expected_endpoints)
tester.perform_tests

describe "spring functional prefix scopes", tags: "functional" do
  it "binds this::handler to the declaring router after predicates and multibyte text" do
    routes = tester.app.endpoints.to_h { |ep| {ep.url, ep} }
    routes["/local/한글"].handler.try(&.name).should eq("LocalRoutes.search")
    routes["/local/one"].handler.try(&.name).should eq("LocalRoutes.show")
    routes["/local/two"].handler.try(&.name).should eq("SecondRoutes.show")
    routes["/local/two"].handler.try(&.line).should eq(36)
    documented = tester.app.endpoints.select(&.url.==("/documented")).to_h { |ep| {ep.method, ep.handler.try(&.name)} }
    documented.should eq({"GET" => "DocumentedRoutes.list", "POST" => "DocumentedRoutes.add"})
  end

  it "reports no unprefixed or catch-all route" do
    urls = tester.endpoints.map { |ep| "#{ep.method} #{ep.url}" }
    ["GET /", "POST /", "PUT /", "GET /{slug}", "GET /stores/{store}", "GET /racks/{rack}",
     "GET /first/{id}", "GET /second/{id}", "GET /red/second/{id}", "GET /blue/first/{id}",
     "GET /c/loaded/{id}", "GET /items/{item}", "GET /left/right/items/{item}",
     "GET /docs/pages/{page}", "GET /legacy/s/{id}", "GET /v2/s/{id}",
     "GET /z/m/{id}", "GET /x/{id}", "GET /keep/{gid}", "GET /skip/{gid}",
     "GET /old/zz", "GET /new/zz"].each do |wrong|
      urls.should_not contain(wrong)
    end
  end

  it "marks only the routes under a prefix it could not evaluate" do
    unresolved = ["/loaded/{id}", "/mapped/{id}", "/pages/{page}", "/s/{id}", "/m/{id}",
                  "/{gid}", "/zz"]
    tester.endpoints.each do |ep|
      if unresolved.includes?(ep.url)
        ep.resolution.should eq({"prefix" => "unresolved"})
      else
        ep.resolution.should be_nil
      end
    end
  end

  it "keeps the source line of the loop body on every expanded route" do
    lines = tester.endpoints.select(&.url.ends_with?("/{slug}")).map(&.details.code_paths.first.line)
    lines.should eq([40, 40])
  end

  it "reads the handler after a predicate that holds a lambda" do
    tester.endpoints.find!(&.url.==("/guarded")).params.map(&.name).should eq(["force"])
  end
end
