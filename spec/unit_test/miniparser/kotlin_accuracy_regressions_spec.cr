require "spec"
require "../../../src/miniparsers/kotlin_route_extractor_ts"
require "../../../src/miniparsers/kotlin_ktor_route_extractor_ts"

private def kotlin_regression_routes(expression : String)
  Noir::TreeSitterKotlinRouteExtractor.extract_routes("class C {\n@GetMapping(#{expression})\nfun handle() = \"\"\n}")
end

private def kotlin_stomp_regression_routes(expression : String, constants = Hash(String, String).new)
  source = "fun configure(registry: StompEndpointRegistry) { registry.addEndpoint(#{expression}) }"
  routes = [] of Noir::TreeSitterKotlinRouteExtractor::Route
  Noir::TreeSitter.parse_kotlin(source) do |root|
    routes = Noir::TreeSitterKotlinRouteExtractor.extract_stomp_routes_from(root, source, constants)
  end
  routes.map(&.path)
end

describe "Kotlin analyzer accuracy regressions" do
  it "does not retain a literal prefix of a dynamic constant initializer" do
    constants = Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(<<-KT)
      const val PATH = "/wrong" + unknown()
      val ROUTE = "/wrong" + suffix
      val TRANSFORMED = "/wrong".lowercase()
      KT
    constants.should be_empty
  end

  it "reads complete single-line raw string constants" do
    constants = Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(<<-'KT')
      object Paths { const val RAW = """/raw/\d""" }
      KT
    constants["Paths.RAW"]?.should eq(%(/raw/\\d))
  end

  it "keeps escaped quotes inside constant values" do
    source = %q(const val PATH = "/say/\"hi\"")
    constants = Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(source)
    constants["PATH"]?.should eq(%(/say/"hi"))
  end

  it "concatenates complete raw and escaped literals in constant initializers" do
    constants = Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(<<-'KT')
      const val PATH = """/raw/\d""" + "/say/\"hi\""
      KT
    constants["PATH"]?.should eq(%(/raw/\\d/say/"hi"))
  end

  it "does not harvest paths from arbitrary annotation calls" do
    routes = kotlin_regression_routes(%(factory("/ghost")))
    routes.map(&.path).should_not contain("/ghost")
    routes.size.should eq(1)
    routes.all?(&.prefix_unresolved?).should be_true
  end

  it "keeps supported annotation arrays" do
    kotlin_regression_routes(%(arrayOf("/a", "/b"))).map(&.path).should eq(["/a", "/b"])
    kotlin_regression_routes(%(kotlin /* namespace */ . arrayOf("/a", "/b"))).map(&.path).should eq(["/a", "/b"])
  end

  it "does not harvest HTTP methods from arbitrary annotation calls" do
    source = <<-KT
      class C {
          @RequestMapping(path = ["/methods"], method = choose(RequestMethod.POST))
          fun handle() = ""
      }
      KT
    Noir::TreeSitterKotlinRouteExtractor.extract_routes(source).map(&.verb).should eq(["ANY"])
    source = source.sub("choose(RequestMethod.POST)", "arrayOf(RequestMethod.POST, RequestMethod.PUT)")
    Noir::TreeSitterKotlinRouteExtractor.extract_routes(source).map(&.verb).should eq(["POST", "PUT"])
  end

  it "does not concatenate subtraction operands" do
    routes = kotlin_regression_routes(%("/a" - "/b"))
    routes.map(&.path).should_not contain("/a/b")
    routes.size.should eq(1)
    routes.all?(&.prefix_unresolved?).should be_true
  end

  it "bounds nested Kotlin route expressions without truncating a path" do
    expression = "(" * 100 + %("/deep") + ")" * 100
    Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes("fun Route.api() { get(#{expression}) {} }").should be_empty
    long_path = "/" + "x" * 3000
    routes = kotlin_regression_routes(%("#{long_path}" + "#{long_path}"))
    routes.size.should eq(1)
    routes.all?(&.prefix_unresolved?).should be_true
  end

  it "bounds valid deeply nested Ktor string expressions" do
    expression = "(" * 100 + %("/deep") + ")" * 100
    source = "fun Route.api() { get(#{expression}) {} }"
    Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source).should be_empty
    source = %(fun Route.api() { get(("/api" + "/users")) {} })
    Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source).map(&.path).should eq(["/api/users"])
  end

  it "does not resolve a STOMP constant by dropping its qualifier" do
    kotlin_stomp_regression_routes("Other.PATH", {"PATH" => "/ghost"}).should be_empty
    constants = {"PATH" => "/ghost", "Paths.PATH" => "/ws"}
    kotlin_stomp_regression_routes("Paths . PATH", constants).should eq(["/ws"])
    kotlin_stomp_regression_routes("Paths /* qualifier */ . PATH", constants).should eq(["/ws"])
    kotlin_stomp_regression_routes("Other . PATH", constants).should be_empty
  end

  it "resolves complete STOMP literal concatenations" do
    kotlin_stomp_regression_routes(%("/api" + "/ws")).should eq(["/api/ws"])
    kotlin_stomp_regression_routes(%("""/raw/\\d""")).should eq([%(/raw/\\d)])
    kotlin_stomp_regression_routes(%(unknown("/ghost"))).should be_empty
  end

  it "resolves fully qualified resource annotations in the same file" do
    source = <<-KT
      @io.ktor.resources.Resource("/typed")
      data class Typed(val search: String = "")
      fun Route.api() { get<Typed> {} }
      KT
    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
    routes.map(&.path).should eq(["/typed"])
    routes.first.query_params.should eq(["search"])
  end

  it "keeps Ktor aliases within the block that declares them" do
    source = <<-KT
      fun Route.api() {
          get("/scope") {
              run {
                  val input = call.request.headers
                  input["X-Inner"]
              }
              val input = mapOf("fake" to "value")
              input["X-Ghost"]
          }
      }
      KT
    route = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source).first
    route.header_params.should eq(["X-Inner"])
  end

  it "restores outer Ktor aliases after a shadowing block" do
    source = <<-KT
      fun Route.api() {
          get("/scope") {
              val input = call.request.headers
              run {
                  val input = mapOf("fake" to "value")
                  input["X-Ghost"]
              }
              input["X-Outer"]
          }
      }
      KT
    route = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source).first
    route.header_params.should eq(["X-Outer"])

    source = source.sub(%(val input = mapOf("fake" to "value")), %(val input = input["X-Inner"])).sub(%(input["X-Ghost"]), "println(input)")
    route = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source).first
    route.header_params.should eq(["X-Inner", "X-Outer"])
  end

  it "follows a local alias of a request input alias" do
    source = <<-KT
      fun Route.api() {
          get("/aliases") {
              val original = call.request.headers
              val forwarded = original
              forwarded["X-Forwarded"]
          }
      }
      KT
    Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source).first.header_params.should eq(["X-Forwarded"])
  end

  it "deduplicates all Ktor parameter locations" do
    source = <<-KT
      fun Route.api() {
          post("/inputs") {
              call.request.headers["X-Token"]
              call.request.headers.get("X-Token")
              call.request.cookies["session"]
              call.request.cookies["session"]
              val form = call.receiveParameters()
              form["title"]
              form.get("title")
          }
      }
      KT
    route = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source).first
    route.header_params.should eq(["X-Token"])
    route.cookie_params.should eq(["session"])
    route.form_params.should eq(["title"])
  end
end
