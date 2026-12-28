require "spec"
require "../../../src/miniparsers/kotlin_ktor_route_extractor_ts"
require "../../../src/miniparsers/http4k_extractor_ts"

private def ktor_key_route(body : String)
  source = %(const val PAGE = "page"\nfun Route.api() { post("/items") {\n#{body}\n} })
  Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source, {"Fields.KEY" => "id", "SECRET" => "wrong"}).first
end

private def http_key_route(body : String)
  source = %(const val PAGE = "page"\nval app = routes("/items" bind POST to { req: Request ->\n#{body}\n}))
  Noir::TreeSitterHttp4kExtractor.extract_routes(source, {"Fields.KEY" => "id", "SECRET" => "wrong"}).first
end

describe "Ktor handler keys" do
  it "reads an indexed query by immutable local" do
    ktor_key_route(%(val key = "search"; call.request.queryParameters[key])).query_params.should eq(["search"])
  end

  it "follows a typed header alias" do
    ktor_key_route(%(val key: String = "X-Org"; val name = key; call.request.header(name))).header_params.should eq(["X-Org"])
  end

  it "uses a file constant in a form read" do
    ktor_key_route(%(call.receiveParameters().getAll(PAGE))).form_params.should eq(["page"])
  end

  it "reads a qualified project constant as a cookie key" do
    ktor_key_route(%(call.request.cookies.get(name = Fields.KEY))).cookie_params.should eq(["id"])
  end

  it "resolves a template containing a file constant" do
    ktor_key_route(%(call.request.headers["X-$PAGE"])).header_params.should eq(["X-page"])
  end

  it "joins a local expression with a qualified template" do
    ktor_key_route(%(val prefix = "form"; val key = prefix + "-${Fields.KEY}"; call.receiveParameters()[key])).form_params.should eq(["form-id"])
  end

  it "resolves the named cookie key after an encoding argument" do
    ktor_key_route(%(val k = "sid"; call.request.cookies.get(encoding = enc, name = k))).cookie_params.should eq(["sid"])
  end

  it "rejects unresolved template fragments but follows nested requests" do
    ktor_key_route(%(call.parameters["by-${call.parameters["term"]}"])).query_params.should eq(["term"])
  end

  it "requires bare constants to be in scope" do
    ktor_key_route(%(call.parameters[SECRET])).query_params.should be_empty
  end

  it "honors local objects that mask constant owners" do
    ktor_key_route(%(val Fields = config; call.parameters[Fields.KEY])).query_params.should be_empty
  end

  it "reads the previous binding in a shadowing initializer" do
    body = %(val key = "id"; if (test) { val key = key + "2"; call.parameters[key] }; call.parameters[key])
    ktor_key_route(body).query_params.should eq(["id2", "id"])
  end

  it "isolates loop bindings from the enclosing constant" do
    ktor_key_route(%(for (PAGE in names) { call.parameters[PAGE] }; call.parameters[PAGE])).query_params.should eq(["page"])
  end

  it "does not fold mutable keys" do
    ktor_key_route(%(var PAGE = "old"; PAGE = input; call.parameters[PAGE])).query_params.should be_empty
  end

  it "isolates a local function parameter called call" do
    body = %(fun read(call: Client) { call.parameters["out"] }; read(client); call.parameters["in"])
    ktor_key_route(body).query_params.should eq(["in"])
  end

  it "isolates a local function parameter hiding a header collection" do
    body = %(val h = call.request.headers; fun read(h: Map<String,String>) { h["out"] }; read(config); h["in"])
    ktor_key_route(body).header_params.should eq(["in"])
  end

  it "drops destructured aliases only after their initializer" do
    body = %(val q = call.parameters; if (test) { val (q, _) = split(q["seed"]); q["out"] }; q["in"])
    ktor_key_route(body).query_params.should eq(["seed", "in"])
  end

  it "does not read a never invoked lambda" do
    ktor_key_route(%(val debug = { call.request.header("X-Out") }; println("debug"))).header_params.should be_empty
  end

  it "removes body evidence from a dead lambda" do
    ktor_key_route(%(val unused = { call.receive<Message>() })).has_body?.should be_false
  end

  it "keeps a called lambda with a captured key" do
    ktor_key_route(%(val k = "sort"; val read = { call.parameters[k] }; read())).query_params.should eq(["sort"])
  end

  it "checks query key presence with contains" do
    ktor_key_route(%(call.request.queryParameters.contains("preview"))).query_params.should eq(["preview"])
  end

  it "checks membership in request headers" do
    ktor_key_route(%(if ("X-Org" in call.request.headers) ok())).header_params.should eq(["X-Org"])
  end

  it "checks negative form membership by alias" do
    ktor_key_route(%(val form = call.receiveParameters(); if (PAGE !in form) fail())).form_params.should eq(["page"])
  end

  it "does not capture unrelated membership tests" do
    ktor_key_route(%(if ("bad" in client.headers) ok(); config.contains("out"))).header_params.should be_empty
  end

  it "does not bind unrelated with methods" do
    ktor_key_route(%(client.with(call.request) { header("out") })).header_params.should be_empty
  end

  it "reads a file constant in a method selector handler" do
    source = %(const val PAGE = "page"\nfun Route.api() { method(HttpMethod.Get) { handle { call.parameters[PAGE] } } })
    Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source).first.query_params.should eq(["page"])
  end
end

describe "http4k handler keys" do
  it "resolves a local query key" do
    http_key_route(%(val key = "search"; req.query(key))).query_params.should eq(["search"])
  end

  it "resolves an aliased header expression" do
    http_key_route(%(val suffix = "Org"; val k = "X-" + suffix; req.header(k))).header_params.should eq(["X-Org"])
  end

  it "uses a file constant in a repeated query read" do
    http_key_route(%(req.queries(PAGE))).query_params.should eq(["page"])
  end

  it "reads a qualified project constant in a form" do
    http_key_route(%(req.form(Fields.KEY))).form_params.should eq(["id"])
  end

  it "resolves a local template in a cookie" do
    http_key_route(%(val k = "session"; req.cookie("app-$k"))).cookie_params.should eq(["app-session"])
  end

  it "resolves an argument label separately from the key" do
    http_key_route(%(req.header(name = "X-${Fields.KEY}"))).header_params.should eq(["X-id"])
  end

  it "does not read a setter key but follows its value" do
    http_key_route(%(val k = "X-Source"; req.header("X-Out", req.header(k)))).header_params.should eq(["X-Source"])
  end

  it "rejects incomplete additions" do
    http_key_route(%(val k = "X-" + dynamic(); req.header(k))).header_params.should be_empty
  end

  it "does not import a global bare name as a request key" do
    http_key_route(%(req.query(SECRET))).query_params.should be_empty
  end

  it "masks a file constant inside lambda parameters" do
    body = %(names.forEach { PAGE -> req.query(PAGE) }; req.header(PAGE))
    route = http_key_route(body)
    route.query_params.should be_empty
    route.header_params.should eq(["page"])
  end

  it "restores immutable values after conditionals" do
    body = %(val k = "outer"; if (test) { val k = "inner"; req.query(k) }; req.query(k))
    http_key_route(body).query_params.should eq(["inner", "outer"])
  end

  it "isolates a helper parameter from its captured request" do
    body = %(fun inspect(req: Client) { req.header("out") }; inspect(client); req.header("in"))
    http_key_route(body).header_params.should eq(["in"])
  end

  it "hides a request behind a destructured local" do
    body = %(if (test) { val (req, _) = split(req.query("seed")); req.query("out") }; req.query("in"))
    http_key_route(body).query_params.should eq(["seed", "in"])
  end

  it "ignores writes and reads in an unused lambda" do
    route = http_key_route(%(val unused = { req.header("X-Old"); req.bodyString() }))
    route.header_params.should be_empty
    route.has_body?.should be_false
  end

  it "keeps a passed lambda's inputs" do
    http_key_route(%(val read = { req.form("item") }; invoke(read))).form_params.should eq(["item"])
  end

  it "reads an implicit with receiver" do
    http_key_route(%(with(req) { query("term") })).query_params.should eq(["term"])
  end

  it "reads an explicit this in run" do
    http_key_route(%(req.run { this.header("X-Org") })).header_params.should eq(["X-Org"])
  end

  it "keeps the outer request in nested receiver scopes" do
    body = %(req.apply { client.run { header("out") }; header("in") })
    http_key_route(body).header_params.should eq(["in"])
  end

  it "does not bind unrelated with methods to requests" do
    http_key_route(%(client.with(req) { query("out") })).query_params.should be_empty
  end

  it "resolves a file key inside a referenced handler" do
    source = %(const val KEY = "id"\nfun find(request: Request): Response = reply(request.query(KEY))\nval app = routes("/find" bind GET to ::find))
    Noir::TreeSitterHttp4kExtractor.extract_routes(source).first.query_params.should eq(["id"])
  end
end

describe "Local request boundaries" do
  it "keeps a Ktor call forwarded under the same name" do
    body = %(fun read(call: ApplicationCall) { call.parameters["live"] }; read(call))
    ktor_key_route(body).query_params.should eq(["live"])
  end

  it "tracks a Ktor collection passed to a helper" do
    body = %(fun read(h: Headers) { h["X-Live"] }; read(call.request.headers))
    ktor_key_route(body).header_params.should eq(["X-Live"])
  end

  it "does not infer a Ktor input from the type of an unrelated argument" do
    body = %(fun read(call: ApplicationCall) { call.parameters["out"] }; read(mock))
    ktor_key_route(body).query_params.should be_empty
  end

  it "keeps an http4k request passed to a same-named parameter" do
    body = %(fun read(req: Request) { req.header("X-Live") }; read(req))
    http_key_route(body).header_params.should eq(["X-Live"])
  end

  it "tracks an http4k request passed by alias to a local function" do
    body = %(val copy = req; fun read(input: Request) { input.query("q") }; read(copy))
    http_key_route(body).query_params.should eq(["q"])
  end

  it "does not assume that a parameter of type Request is an input" do
    body = %(fun read(req: Request) { req.header("X-Out") }; read(outbound))
    http_key_route(body).header_params.should be_empty
  end

  it "does not give an object literal the enclosing http4k receiver" do
    body = %(req.run { val other = object : Client() { fun send() = this.header("out") }; other.send(); header("in") })
    http_key_route(body).header_params.should eq(["in"])
  end

  it "does not give an object literal the enclosing Ktor receiver" do
    body = %(call.request.run { val other = object : Client() { fun send() = this.header("out") }; other.send(); header("in") })
    ktor_key_route(body).header_params.should eq(["in"])
  end

  it "does not infer Spring header names in http4k" do
    http_key_route(%(req.header(HttpHeaders.X_CUSTOM))).header_params.should be_empty
  end

  it "does not infer Spring header names in Ktor" do
    ktor_key_route(%(call.request.header(HttpHeaders.X_CUSTOM))).header_params.should be_empty
  end
end

describe "Repeated and wrapped local calls" do
  it "retains the second Ktor invocation when the first uses an unrelated object" do
    body = %(fun read(call: ApplicationCall) = call.parameters["id"]; read(other); read(call))
    ktor_key_route(body).query_params.should eq(["id"])
  end

  it "does not stop at the first unrelated http4k argument" do
    body = %(fun read(req: Request) = req.header("X-Tag"); read(other); read(req))
    http_key_route(body).header_params.should eq(["X-Tag"])
  end

  it "passes a request through an initializer call" do
    body = %(fun read(input: Request) = input.query("id"); val id = read(req))
    http_key_route(body).query_params.should eq(["id"])
  end

  it "recognizes a direct Ktor helper call consumed by another call" do
    body = %(fun read(input: ApplicationCall) = input.request.header("X"); println(read(call)))
    ktor_key_route(body).header_params.should eq(["X"])
  end

  it "rejects a forwarded name from a different lambda's scope" do
    body = %(fun read(input: Request) = input.query("out"); clients.map { req -> read(req) })
    http_key_route(body).query_params.should be_empty
  end

  it "rejects a rewritten collection before its local helper call" do
    body = %(var h = call.request.headers; fun read(input: Headers) = input["out"]; h = other; read(h))
    ktor_key_route(body).header_params.should be_empty
  end
end
