require "spec"
require "../../../src/miniparsers/kotlin_ktor_route_extractor_ts"

private def ktor_selector_routes(body : String, declarations : String = "")
  Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes("#{declarations}\nfun Route.api() { #{body} }")
end

describe "Ktor selector precision" do
  it "reads a named path value instead of a constant matching its label" do
    routes = ktor_selector_routes(%(get(path = "/live") {}), %(const val path = "/ghost"))
    routes.map(&.path).should eq(["/live"])
  end

  it "does not interpret other named arguments as paths" do
    routes = ktor_selector_routes(%(route(method = HttpMethod.Get, path = "/live") { handle {} }), %(const val method = "/ghost"))
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/live"}])
  end

  it "keeps outbound clients and collection lookups out of routing" do
    routes = ktor_selector_routes(%(val remote = client.get("/remote"); values.get("/lookup"); client.post("/send") {}; get("/live") {}))
    routes.map(&.path).should eq(["/live"])
  end

  it "keeps an explicit this receiver on a route registration" do
    routes = ktor_selector_routes(%(this.get("/live") {}))
    routes.map(&.path).should eq(["/live"])
  end

  it "keeps comments between the callee, path label, and trailing lambda" do
    routes = ktor_selector_routes(%(this /* receiver */ .get(/* argument */ path = /* value */ "/live") /* handler */ {}))
    routes.map(&.path).should eq(["/live"])
  end

  it "does not replace an unknown static remote path with the resource package" do
    ktor_selector_routes(%(staticResources(remotePath = loadPath(), basePackage = "files"))).should be_empty
  end

  it "finds a static remote path after the named resource package" do
    routes = ktor_selector_routes(%(staticResources(basePackage = "files", remotePath = "/assets")))
    routes.map(&.path).should eq(["/assets"])
  end

  it "resolves static mount constants and concatenations" do
    routes = ktor_selector_routes(%(staticResources(ROOT + "/assets", "files")), %(const val ROOT = "/api"))
    routes.map(&.path).should eq(["/api/assets"])
  end

  it "keeps static mount configuration strings out of the path" do
    routes = ktor_selector_routes(%(staticFiles(dir = File("uploads"), remotePath = "/files") { default("index.html") }))
    routes.map(&.path).should eq(["/files"])
  end

  it "preserves qualified static mounts supported by earlier scans" do
    routes = ktor_selector_routes(%(val current = this; current.staticResources("/assets", "files")))
    routes.map(&.path).should eq(["/assets"])
  end

  it "does not fall back to the enclosing prefix for an unresolved resource" do
    ktor_selector_routes(%(route("/api") { resource<Missing> { get {} } })).should be_empty
  end

  it "keeps typed resource handlers passed as values" do
    routes = ktor_selector_routes(%(get<Item>(body = handler)), %(@Resource("/items") class Item))
    routes.map(&.path).should eq(["/items"])
  end

  it "does not replace an explicitly unknown typed path with a resource path" do
    routes = ktor_selector_routes(%(get<Item>(path = loadPath()) {}), %(@Resource("/items") class Item))
    routes.should be_empty
  end

  it "keeps method handlers passed as callable references" do
    routes = ktor_selector_routes(%(method(HttpMethod.Get) { handle(::serve) }))
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/"}])
  end

  it "supports TRACE and CONNECT method selectors" do
    routes = ktor_selector_routes(%(route("/trace", HttpMethod.Trace) { handle {} }; method(HttpMethod.Connect) { handle {} }))
    routes.map { |r| {r.verb, r.path} }.should eq([{"TRACE", "/trace"}, {"CONNECT", "/"}])
  end

  it "rejects method properties on unrelated owners" do
    ktor_selector_routes(%(method(Other.Get) { handle {} })).should be_empty
  end

  it "keeps qualified and explicitly aliased Ktor HTTP method owners" do
    routes = ktor_selector_routes(%(method((io.ktor.http.HttpMethod.Get)) { handle {} }; method(Verb.Post) { handle {} }), "import io.ktor.http.HttpMethod as Verb")
    routes.map(&.verb).should eq(["GET", "POST"])
  end

  it "keeps legacy method-value spelling for directly imported aliases" do
    imports = "import io.ktor.http.HttpMethod.Companion.Get as GET\nimport io.ktor.http.HttpMethod.Companion.Head as head"
    routes = ktor_selector_routes(%(method(GET) { handle {} }; method(head) { handle {} }), imports)
    routes.map(&.verb).should eq(["GET", "HEAD"])
  end

  it "keeps explicit companion owners including an aliased class" do
    routes = ktor_selector_routes(<<-KT, "import io.ktor.http.HttpMethod as Verb")
      method(HttpMethod.Companion.Get) { handle {} }
      method(io.ktor.http.HttpMethod.Companion.Post) { handle {} }
      method(Verb.Companion.Put) { handle {} }
      KT
    routes.map(&.verb).should eq(["GET", "POST", "PUT"])
  end

  it "keeps a directly imported Ktor companion object" do
    routes = ktor_selector_routes(%(method(Verbs.Delete) { handle {} }), "import io.ktor.http.HttpMethod.Companion as Verbs")
    routes.map(&.verb).should eq(["DELETE"])
  end

  it "prefers a resolved string path over a method-shaped constant name" do
    routes = ktor_selector_routes(%(route(GET) { handle {} }), %(const val GET = "/literal"))
    routes.map { |route| {route.verb, route.path} }.should eq([{"ANY", "/literal"}])
  end

  it "does not register nested routes beneath an unknown method selector" do
    ktor_selector_routes(%(method(configuredMethod) { get("/unknown") {} })).should be_empty
  end

  it "attributes each method handler's inputs to its own route" do
    routes = ktor_selector_routes(<<-KT)
      route("/items") {
          method(HttpMethod.Get) {
              handle { call.parameters["getOnly"] }
              route("/detail") { handle { call.parameters["detailOnly"] } }
          }
      }
      KT
    routes.map { |r| {r.verb, r.path, r.query_params} }.should eq([
      {"GET", "/items", ["getOnly"]},
      {"GET", "/items/detail", ["detailOnly"]},
    ])
  end

  it "does not borrow a nested handler for an outer method selector" do
    routes = ktor_selector_routes(%(method(HttpMethod.Get) { route("/inner") { handle {} } }))
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/inner"}])
  end

  it "does not serve the intersection of incompatible method selectors" do
    ktor_selector_routes(%(method(HttpMethod.Get) { method(HttpMethod.Post) { handle {} } })).should be_empty
    ktor_selector_routes(%(method(HttpMethod.Get) { post("/unreachable") {} })).should be_empty
  end

  it "keeps pathless handlers that accept any method" do
    routes = ktor_selector_routes(%(route("/any") { handle { call.parameters["q"] } }))
    routes.map { |r| {r.verb, r.path, r.query_params} }.should eq([{"ANY", "/any", ["q"]}])
  end
end
