require "spec"
require "../../../src/models/logger"
require "../../../src/miniparsers/kotlin_ktor_route_extractor_ts"
require "../../../src/miniparsers/http4k_extractor_ts"

private def reference_ktor(body : String)
  Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(
    %(fun Route.api() { get("/live") { #{body} } }), {"Keys.FIELD" => "field"}
  ).first
end

private def reference_http4k(body : String)
  Noir::TreeSitterHttp4kExtractor.extract_routes(
    %(val app = routes("/live" bind GET to { req: Request -> #{body} })), {"Keys.FIELD" => "field"}
  ).first
end

private def reference_spring(body : String)
  source = %(class Api { fun read(req: HttpServletRequest) { #{body} } })
  params = [] of Param
  Noir::TreeSitter.parse_kotlin(source) do |root|
    method = Noir::TreeSitterKotlinParameterExtractor.index_functions_from(root, source)["Api#read"]
    params = Noir::TreeSitterKotlinParameterExtractor.extract_method_parameters_from_method(
      method, source, "GET", nil,
      Hash(String, Array(Noir::TreeSitterKotlinParameterExtractor::FieldInfo)).new,
      {"Keys.FIELD" => "field"}
    )
  end
  params.map { |param| {param.name, param.param_type} }
end

describe "Kotlin constant reference trivia" do
  it "reads a Ktor query key with navigation whitespace" do
    reference_ktor(%(call.parameters[Keys . FIELD])).query_params.should eq(["field"])
  end

  it "reads a Ktor header key with navigation comments" do
    reference_ktor(%(call.request.header(Keys /* owner */ . FIELD))).header_params.should eq(["field"])
  end

  it "reads a Ktor cookie key with an escaped identifier" do
    reference_ktor(%(call.request.cookies[Keys.`FIELD`])).cookie_params.should eq(["field"])
  end

  it "reads a Ktor form key with a newline after the navigation dot" do
    reference_ktor(%(call.receiveParameters()[Keys.\nFIELD])).form_params.should eq(["field"])
  end

  it "does not resolve a commented reference through a shadowed owner" do
    reference_ktor(%(val Keys = config; call.parameters[Keys /* owner */ . FIELD])).query_params.should be_empty
  end

  it "reads an http4k query key with navigation whitespace" do
    reference_http4k(%(req.query(Keys . FIELD))).query_params.should eq(["field"])
  end

  it "reads an http4k header key with navigation comments" do
    reference_http4k(%(req.header(Keys /* owner */ . FIELD))).header_params.should eq(["field"])
  end

  it "reads an http4k form key with an escaped identifier" do
    reference_http4k(%(req.form(Keys.`FIELD`))).form_params.should eq(["field"])
  end

  it "keeps the value of a backtick name containing spaces" do
    source = %(fun Route.api() { get("/live") { call.parameters[Keys.`field name`] } })
    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source, {"Keys.field name" => "spaced", "Keys.fieldname" => "wrong"})
    routes.first.query_params.should eq(["spaced"])
  end

  it "reads a servlet query key with navigation whitespace" do
    reference_spring(%(req.getParameter(Keys . FIELD))).should eq([{"field", "query"}])
  end

  it "reads a servlet header key with navigation comments" do
    reference_spring(%(req.getHeader(Keys /* owner */ . FIELD))).should eq([{"field", "header"}])
  end

  it "reads a servlet query key with an escaped identifier" do
    reference_spring(%(req.getParameter(Keys.`FIELD`))).should eq([{"field", "query"}])
  end

  it "resolves a Ktor path constant with navigation comments" do
    source = %(fun Route.api() { get(Keys /* owner */ . PATH) {} })
    Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source, {"Keys.PATH" => "/live"}).map(&.path).should eq(["/live"])
  end

  it "resolves an http4k path constant with navigation whitespace" do
    source = %(val app = routes(Keys . PATH bind GET to { Response(OK) }))
    Noir::TreeSitterHttp4kExtractor.extract_routes(source, {"Keys.PATH" => "/live"}).map(&.path).should eq(["/live"])
  end

  it "resolves a Spring mapping constant with navigation comments" do
    source = %(@RestController class Api { @GetMapping(Keys /* owner */ . PATH) fun read() = "ok" })
    Noir::TreeSitterKotlinRouteExtractor.extract_routes(source, {"Keys.PATH" => "/live"}).map(&.path).should eq(["/live"])
  end

  it "does not read arbitrary calls as constant owners" do
    reference_ktor(%(call.parameters[factory().FIELD])).query_params.should be_empty
  end
end
