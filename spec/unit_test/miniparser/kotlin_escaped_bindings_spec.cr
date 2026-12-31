require "spec"
require "../../../src/models/logger"
require "../../../src/miniparsers/kotlin_ktor_route_extractor_ts"
require "../../../src/miniparsers/http4k_extractor_ts"

private def escaped_ktor(body : String)
  source = %(const val PAGE = "page"\nfun Route.api() { get("/live") { #{body} } })
  Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source, {"Keys.FIELD" => "field"}).first
end

describe "Kotlin escaped request bindings" do
  it "keeps a quoted Ktor owner from exposing a project constant" do
    escaped_ktor(%(val `Keys` = config; call.parameters[`Keys`.FIELD])).query_params.should be_empty
  end

  it "keeps a quoted http4k owner from exposing a project constant" do
    source = %(val app = routes("/live" bind GET to { req: Request -> val `Keys` = config; req.query(`Keys`.FIELD) }))
    Noir::TreeSitterHttp4kExtractor.extract_routes(source, {"Keys.FIELD" => "field"}).first.query_params.should be_empty
  end

  it "keeps a quoted servlet owner from exposing a project constant" do
    source = %(class Api { fun read(req: HttpServletRequest) { val `Keys` = config; req.getParameter(`Keys`.FIELD) } })
    params = [] of Param
    Noir::TreeSitter.parse_kotlin(source) do |root|
      method = Noir::TreeSitterKotlinParameterExtractor.index_functions_from(root, source)["Api#read"]
      params = Noir::TreeSitterKotlinParameterExtractor.extract_method_parameters_from_method(
        method, source, "GET", nil,
        Hash(String, Array(Noir::TreeSitterKotlinParameterExtractor::FieldInfo)).new,
        {"Keys.FIELD" => "field"}
      )
    end
    params.should be_empty
  end

  it "keeps spaces inside a quoted local key binding" do
    escaped_ktor(%(val `query key` = "search"; call.parameters[`query key`])).query_params.should eq(["search"])
  end

  it "reads an ordinary file constant through a quoted reference" do
    escaped_ktor(%(call.parameters[`PAGE`])).query_params.should eq(["page"])
  end
end
