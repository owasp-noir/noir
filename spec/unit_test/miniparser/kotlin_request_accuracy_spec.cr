require "spec"
require "../../../src/models/logger"
require "../../../src/miniparsers/kotlin_parameter_extractor_ts"

private alias AccuracyInputs = Noir::TreeSitterKotlinParameterExtractor

private def request_rows(body : String, signature = "r: HttpServletRequest", mapping = "", functional = false, conditions = false, verb = "GET")
  source = "class Api {\n#{mapping}\nfun read(#{signature}) {\n#{body}\n}\n}"
  rows = [] of Tuple(String, String, String)
  fields = {"Message" => [AccuracyInputs::FieldInfo.new("subject", "public", true, "")]}
  project = {"Keys.PAGE" => "page", "Keys.MODE" => "mode"}
  local = {"FIELD" => "field", "LIMIT" => "10"}
  Noir::TreeSitter.parse_kotlin(source) do |root|
    method = AccuracyInputs.index_functions_from(root, source)["Api#read"]
    params = if functional
               AccuracyInputs.extract_server_request_parameters_from_method(method, source, "POST", nil, fields, project, local)
             elsif conditions
               AccuracyInputs.extract_route_conditions_from_method(method, source, verb, project, local)
             else
               AccuracyInputs.extract_method_parameters_from_method(method, source, verb, nil, fields, project, local)
             end
    params.each { |param| rows << {param.name, param.param_type, param.value} }
  end
  rows.sort
end

private def servlet_keys(body : String, signature = "r: HttpServletRequest")
  request_rows(body, signature).map { |key, location, _| {key, location} }
end

private def server_keys(body : String)
  request_rows(body, "req: ServerRequest", functional: true).map { |key, location, _| {key, location} }
end

describe "Kotlin request key values" do
  it "resolves an immutable key at its read" do
    servlet_keys(%(val key = "search"; r.getParameter(key))).should eq([{"search", "query"}])
  end

  it "follows a typed key through another local" do
    servlet_keys(%(val key: String = "X-Org"; val copy = key; r.getHeader(copy))).should eq([{"X-Org", "header"}])
  end

  it "resolves a parenthesized key from a map" do
    servlet_keys(%(val key = ("user" + "Id"); q[key]), "@RequestParam q: Map<String,String>").should eq([{"userId", "query"}])
  end

  it "accepts a short template referencing a file constant" do
    servlet_keys(%(r.getHeader("X-$FIELD"))).should eq([{"X-field", "header"}])
  end

  it "accepts a qualified expression in a template" do
    servlet_keys(%(r.getParameter("from-${Keys.PAGE}"))).should eq([{"from-page", "query"}])
  end

  it "combines local templates with an independent suffix" do
    servlet_keys(%(val prefix = "X"; val key = "${prefix}-" + FIELD; r.getHeader(key))).should eq([{"X-field", "header"}])
  end

  it "resolves a key on a functional cookie map" do
    server_keys(%(val cookie = "session"; req.cookies().getFirst(cookie))).should eq([{"session", "cookie"}])
  end

  it "rejects a partial dynamic local expression" do
    servlet_keys(%(val key = "X-" + suffix(); r.getHeader(key))).should be_empty
  end

  it "keeps the source value when an inner block shadows a local" do
    body = %(val key = "outer"; if (ok) { val key = "inner"; r.getParameter(key) }; r.getParameter(key))
    servlet_keys(body).should eq([{"inner", "query"}, {"outer", "query"}])
  end

  it "rejects the lambda argument masking a local key" do
    servlet_keys(%(val k = "query"; rows.map { k -> r.getHeader(k) }; r.getParameter(k))).should eq([{"query", "query"}])
  end

  it "does not resolve a project constant through a local object" do
    servlet_keys(%(val Keys = buildKeys(); r.getParameter(Keys.PAGE))).should be_empty
  end

  it "does not resolve a project constant through a parameter" do
    servlet_keys(%(r.getParameter(Keys.PAGE)), "r: HttpServletRequest, Keys: DynamicKeys").should be_empty
  end

  it "rejects a shadowed HttpHeaders receiver" do
    servlet_keys(%(val HttpHeaders = external(); r.getHeader(HttpHeaders.ACCEPT))).should be_empty
  end

  it "does not synthesize a header from a property access" do
    servlet_keys(%(r.getHeader(HttpHeaders.runtimeName))).should be_empty
  end

  it "resolves a fully qualified Spring header constant" do
    servlet_keys(%(r.getHeader(org.springframework.http.HttpHeaders.IF_NONE_MATCH))).should eq([{"If-None-Match", "header"}])
  end

  it "does not lose a nested accessor used inside a dynamic key" do
    servlet_keys(%(r.getHeader("X-${r.getParameter("id")}"))).should eq([{"id", "query"}])
  end
end

describe "Kotlin Spring scoped request receivers" do
  it "reads unqualified servlet methods in with" do
    servlet_keys(%(with(r) { getParameter("page"); getHeader("X") })).should eq([{"X", "header"}, {"page", "query"}])
  end

  it "resolves this on a nullable run receiver" do
    servlet_keys(%(r?.run { this.getHeader("X-Id") }), "r: HttpServletRequest?").should eq([{"X-Id", "header"}])
  end

  it "keeps apply's identity and its inner reads" do
    servlet_keys(%(val copy = r.apply { getHeader("X") }; copy.getParameter("q"))).should eq([{"X", "header"}, {"q", "query"}])
  end

  it "follows an also chain" do
    servlet_keys(%(r.also { it.getHeader("H") }.getParameter("sort"))).should eq([{"H", "header"}, {"sort", "query"}])
  end

  it "follows a filtered nullable receiver" do
    servlet_keys(%(r.takeIf { valid(it) }?.getHeader("X"))).should eq([{"X", "header"}])
  end

  it "does not assume let returns its receiver" do
    servlet_keys(%(r.let { other }.getHeader("out"))).should be_empty
  end

  it "resolves an implicit servlet parameter map" do
    servlet_keys(%(r.run { parameterMap["limit"] })).should eq([{"limit", "query"}])
  end

  it "reads a nested functional header receiver" do
    server_keys(%(with(req.headers()) { firstHeader("X-Org") })).should eq([{"X-Org", "header"}])
  end

  it "uses the innermost scope and restores its parent" do
    body = %(with(req) { with(other) { header("skip") }; headers().firstHeader("keep") })
    server_keys(body).should eq([{"keep", "header"}])
  end

  it "keeps outer captures through a receiver scope" do
    server_keys(%(req.let { with(it.queryParams()) { getFirst("page"); it.header("X") } })).should eq([{"X", "header"}, {"page", "query"}])
  end

  it "recognizes a functional body read through run" do
    server_keys(%(req.run { awaitBody<Message>() })).should eq([{"subject", "json"}])
  end

  it "does not treat an unrelated member named with as a scope" do
    servlet_keys(%(client.with(r) { getHeader("out") })).should be_empty
  end

  it "keeps arbitrary run blocks from supplying a request" do
    servlet_keys(%(r.apply { client.run { getHeader("out") }; getHeader("live") })).should eq([{"live", "header"}])
  end

  it "follows a map through a Kotlin fallback lambda" do
    servlet_keys(%(q.getOrElse("page") { q["start"] }), "@RequestParam q: Map<String,String>").should eq([{"page", "query"}, {"start", "query"}])
  end

  it "skips a never referenced lambda value" do
    servlet_keys(%(val unused = { r.getHeader("out") }; r.getParameter("in"))).should eq([{"in", "query"}])
  end

  it "retains a locally invoked lambda value" do
    servlet_keys(%(val read = { r.getHeader("X") }; read())).should eq([{"X", "header"}])
  end
end

describe "Kotlin Spring request mapping predicates" do
  it "does not suppress a query predicate when a header shares the name" do
    request_rows("", %(@RequestHeader("mode") header: String), %(@GetMapping("/x", params = ["mode=full"]))).should eq([{"mode", "header", ""}, {"mode", "query", "full"}])
  end

  it "keeps a cookie and a same-named query" do
    request_rows("", %(@CookieValue("id") sid: String), %(@GetMapping("/x", params = ["id"]))).should eq([{"id", "cookie", ""}, {"id", "query", ""}])
  end

  it "does not repeat an already bound header" do
    request_rows("", %(@RequestHeader("X") id: String), %(@GetMapping("/x", headers = ["X"]))).should eq([{"X", "header", ""}])
  end

  it "compares header names case insensitively" do
    request_rows("", %(@RequestHeader("X-Org") id: String), %(@GetMapping("/x", headers = ["x-org"]))).should eq([{"X-Org", "header", ""}])
  end

  it "keeps different query name case" do
    request_rows("", "", %(@GetMapping("/x", params = ["term", "Term"]))).size.should eq(2)
  end

  it "rejects interpolated fragments with an unknown value" do
    request_rows("", "", %(@GetMapping("/x", params = ["mode-$runtime"]))).should be_empty
  end

  it "uses a complete addition for a predicate" do
    request_rows("", "", %(@GetMapping("/x", params = [Keys.MODE + "=full"]))).should eq([{"mode", "query", "full"}])
  end

  it "resolves constants inside a predicate value" do
    request_rows("", "", %(@GetMapping("/x", params = ["size=$LIMIT"]))).should eq([{"size", "query", "10"}])
  end

  it "does not harvest arguments of unknown factories" do
    request_rows("", "", %(@GetMapping("/x", headers = makeHeaders("X-Not-A-Key")))).should be_empty
  end

  it "accepts kotlin.arrayOf and ignores comments in expressions" do
    request_rows("", "", %(@GetMapping("/x", headers = kotlin.arrayOf("X-" + /* note */ "Id")))).should eq([{"X-Id", "header", ""}])
  end

  it "keeps the negated identity in route conditions without sending it" do
    mapping = %(@GetMapping("/x", params = ["!" + Keys.MODE]))
    request_rows("", "", mapping).should be_empty
    request_rows("", "", mapping, conditions: true).should eq([{"!mode", "query", ""}])
  end

  it "keeps distinct predicates on one key" do
    request_rows("", "", %(@GetMapping("/x", params = ["id!=1", "id!=2"])), conditions: true).size.should eq(2)
  end

  it "resolves a templated annotation name and default" do
    request_rows("", %(@RequestParam(name = "min-$FIELD", defaultValue = "$LIMIT") q: String)).should eq([{"min-field", "query", "10"}])
  end
end

describe "Kotlin Spring request input boundaries" do
  it "keeps a mapping filter beside the same JSON field on POST" do
    request_rows("", "@RequestBody msg: Message", %(@PostMapping(params = ["subject=brief"])), verb: "POST").should eq([{"subject", "json", ""}, {"subject", "query", "brief"}])
  end

  it "uses the query string for filters alongside a JSON body" do
    request_rows("", "@RequestBody msg: Message", %(@PutMapping(params = ["version"])), verb: "PUT").should eq([{"subject", "json", ""}, {"version", "query", ""}])
  end

  it "retains ordinary POST form predicates" do
    request_rows("", "", %(@PostMapping(params = ["format"])), verb: "POST").should eq([{"format", "form", ""}])
  end

  it "coalesces header reads across case variants" do
    servlet_keys(%(r.getHeader("X-Id"); r.getHeaders("x-id"))).should eq([{"X-Id", "header"}])
  end

  it "prefers the declared spelling of a repeated header" do
    servlet_keys(%(r.getHeader("x-id")), %(r: HttpServletRequest, @RequestHeader("X-ID") id: String)).should eq([{"X-ID", "header"}])
  end

  it "preserves case-sensitive cookie reads" do
    server_keys(%(req.cookies()["sid"]; req.cookies()["SID"])).should eq([{"SID", "cookie"}, {"sid", "cookie"}])
  end

  it "does not infer the request behind a local parameter map" do
    servlet_keys(%(r.run { val parameterMap = other; parameterMap["out"] })).should be_empty
  end

  it "ignores a locally bound function hiding an implicit request method" do
    servlet_keys(%(with(r) { val getHeader = other::header; getHeader("out") })).should be_empty
  end

  it "does not bind the request to an object literal's this" do
    body = %(r.run { val proxy = object : Client() { fun trace() = this.getHeader("out") }; proxy.trace() })
    servlet_keys(body).should be_empty
  end

  it "keeps explicit request reads in a nested object" do
    body = %(r.run { val proxy = object : Client() { fun trace() = r.getHeader("in") }; proxy.trace() })
    servlet_keys(body).should eq([{"in", "header"}])
  end

  it "accepts a fully qualified scope function" do
    servlet_keys(%(kotlin.with(r) { getIntHeader("X-Size") })).should eq([{"X-Size", "header"}])
  end

  it "does not expand a growing expression past the size limit" do
    body = %(val k0 = "k"; ) + (1..13).map { |n| "val k#{n} = k#{n - 1} + k#{n - 1}; " }.join + "r.getHeader(k13)"
    servlet_keys(body).should be_empty
  end
end

describe "Kotlin Spring lambda call forms" do
  it "retains outer it in the default lambda of getOrElse" do
    server_keys(%(req.let { it.queryParams().getOrElse("page") { it.header("X-Page") } })).should eq([{"X-Page", "header"}, {"page", "query"}])
  end

  it "resolves a parenthesized run argument" do
    servlet_keys(%(r.run({ getHeader("X") }))).should eq([{"X", "header"}])
  end

  it "preserves identity for a named apply block" do
    servlet_keys(%(r.apply(block = { getHeader("X") }).getParameter("page"))).should eq([{"X", "header"}, {"page", "query"}])
  end

  it "uses the explicit parameter of a parenthesized also" do
    servlet_keys(%(r.also({ input -> input.getHeader("X-Org") }))).should eq([{"X-Org", "header"}])
  end

  it "binds a with block inside parentheses" do
    servlet_keys(%(with(r, { getHeader("X-Id") }))).should eq([{"X-Id", "header"}])
  end

  it "does not bind with to another object's method" do
    servlet_keys(%(client.with(r, { getHeader("out") }))).should be_empty
  end

  it "handles getOrElse with two explicit arguments" do
    server_keys(%(req.queryParams().getOrElse("size", { req.header("X-Size") }))).should eq([{"X-Size", "header"}, {"size", "query"}])
  end

  it "keeps a request key inside a non-scope argument" do
    servlet_keys(%(client.run(r.getHeader("X-Id")))).should eq([{"X-Id", "header"}])
  end

  it "keeps a request alias through successive scope functions" do
    servlet_keys(%(r.also { it.getHeader("X") }.apply { getParameter("id") }.getHeader("Y"))).should eq([{"X", "header"}, {"Y", "header"}, {"id", "query"}])
  end
end
