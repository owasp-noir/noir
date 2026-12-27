require "spec"
require "../../../src/miniparsers/kotlin_ktor_route_extractor_ts"
require "../../../src/miniparsers/http4k_extractor_ts"

private def ktor_scoped_handler(body : String)
  Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes("fun Route.api() { post(\"/test\") { #{body} } }").first
end

describe "Kotlin handler scope precision" do
  it "retains input reads in called local functions" do
    route = ktor_scoped_handler(%(fun inputs() { call.parameters["page"] }; inputs()))
    route.query_params.should eq(["page"])
    source = %(val app = routes("/x" bind GET to { req: Request -> fun inputs() { req.query("page") }; inputs() }))
    Noir::TreeSitterHttp4kExtractor.extract_routes(source).first.query_params.should eq(["page"])
  end

  it "retains called local classes and their constructor inputs" do
    route = ktor_scoped_handler(%(class Local { val initial = call.parameters["init"]; fun read() { call.parameters["page"] } }; Local().read()))
    route.query_params.should eq(["init", "page"])
    source = %(val app = routes("/x" bind GET to { req: Request -> class Local { fun read() { req.query("page") } }; Local().read() }))
    Noir::TreeSitterHttp4kExtractor.extract_routes(source).first.query_params.should eq(["page"])
  end

  it "retains bodies reached through local callable references" do
    route = ktor_scoped_handler(%(fun inputs() { call.parameters["page"] }; consume(::inputs)))
    route.query_params.should eq(["page"])
  end

  it "retains a local callable invoked from an executable string template" do
    route = ktor_scoped_handler(%q(fun inputs() { call.parameters["page"] }; println("${inputs()}")))
    route.query_params.should eq(["page"])
  end

  it "does not treat an uncalled function's self reference as a call" do
    route = ktor_scoped_handler(%(fun unused() { call.parameters["ghost"]; unused() }; call.parameters["live"]))
    route.query_params.should eq(["live"])
  end

  it "does not activate a local declaration from a different handler's name" do
    source = <<-KT
      fun Route.api() {
          get("/first") { fun inputs() { call.parameters["ghost"] }; call.parameters["live"] }
          get("/second") { inputs() }
      }
      KT
    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
    routes.map(&.query_params).should eq([["live"], [] of String])
  end

  it "keeps possible callable inputs when a reference scope exceeds its size budget" do
    padding = "// " + "x" * 70_000
    route = ktor_scoped_handler("#{padding}\nfun inputs() { call.parameters[\"page\"] }; inputs()")
    route.query_params.should eq(["page"])
  end

  it "keeps a callable after many literal mentions of its name" do
    mentions = %(println("inputs");) * 1030
    route = ktor_scoped_handler("#{mentions}\nfun inputs() { call.parameters[\"page\"] }; inputs()")
    route.query_params.should eq(["page"])
  end

  it "does not treat comments or literal text as a local callable reference" do
    route = ktor_scoped_handler(%(fun unused() { call.parameters["ghost"] }; println("unused"); /* unused */ call.parameters["live"]))
    route.query_params.should eq(["live"])
  end

  it "finds escaped Unicode local names using byte offsets" do
    route = ktor_scoped_handler(%(// 설명\nfun `입력`() { call.parameters["page"] }; `입력`()))
    route.query_params.should eq(["page"])
  end

  it "retains possible local inputs when Kotlin syntax needs parser recovery" do
    route = ktor_scoped_handler(%(fun `입력`() { call.parameters["page"] }; 입력()))
    route.query_params.should eq(["page"])
  end

  it "excludes uncalled local functions from Ktor inputs" do
    route = ktor_scoped_handler(%(fun unused() { call.parameters["ghost"] }; call.parameters["live"]))
    route.query_params.should eq(["live"])
  end

  it "excludes deferred local class methods from Ktor inputs" do
    route = ktor_scoped_handler(%(class Local { fun run() { call.parameters["ghost"] } }; call.parameters["live"]))
    route.query_params.should eq(["live"])
  end

  it "keeps live anonymous object initializers in their own scope" do
    route = ktor_scoped_handler(<<-KT)
      val params = call.parameters
      val helper = object {
          val params = localParameters()
          val page = call.parameters["initial"]
          fun unused() { call.parameters["ghost"] }
      }
      params["after"]
      KT
    route.query_params.should eq(["initial", "after"])
  end

  it "hides a Ktor call shadowed by a for loop variable" do
    route = ktor_scoped_handler(%(for (call in calls) { call.parameters["ghost"] }; call.parameters["live"]))
    route.query_params.should eq(["live"])
  end

  it "hides Ktor collections shadowed by destructured loop variables" do
    route = ktor_scoped_handler(%(val params = call.parameters; for ((params, other) in pairs) { params["ghost"] }; params["live"]))
    route.query_params.should eq(["live"])
  end

  it "hides a Ktor call shadowed by a catch parameter" do
    route = ktor_scoped_handler(%(try { work() } catch (call: Throwable) { call.parameters["ghost"] }; call.parameters["live"]))
    route.query_params.should eq(["live"])
  end

  it "hides an outer it collection in an unrelated nested lambda" do
    route = ktor_scoped_handler(%(val it = call.parameters; rows.forEach { it["ghost"] }; it["live"]))
    route.query_params.should eq(["live"])
  end

  it "respects a parameter shadowing call on the route handler itself" do
    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(%(fun Route.api() { post<Payload>("/x") { call -> call.parameters["ghost"] } }))
    routes.first.query_params.should be_empty
  end

  it "preserves call inputs forwarded through indexed handler wrappers" do
    source = <<-KT
      typealias Handler = suspend (ApplicationCall) -> Unit
      fun Route.serve(path: String, block: Handler): Route {
          return route(path) {
              get { call.request.headers["X-Group"]; block(call) }
              post { block(call) }
          }
      }
      fun Route.api() {
          serve("/events") { call -> call.request.headers["X-Client"] }
      }
      KT
    wrappers = Noir::TreeSitterKotlinKtorRouteExtractor::WrapperIndex.new
    Noir::TreeSitterKotlinKtorRouteExtractor.index_wrappers(source, wrappers)
    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_file_routes(source, wrappers: wrappers).routes
    routes.map { |route| {route.verb, route.path, route.header_params} }.should eq([
      {"GET", "/events", ["X-Client", "X-Group"]},
      {"POST", "/events", ["X-Client"]},
    ])
  end

  it "follows Ktor collection receivers through let and also" do
    route = ktor_scoped_handler(%(call.parameters.let { p -> p["page"] }; call.request.headers.also { it["X-Key"] }))
    route.query_params.should eq(["page"])
    route.header_params.should eq(["X-Key"])
  end

  it "selects a named request key after a cookie encoding argument" do
    route = ktor_scoped_handler(%(call.request.cookies.get(encoding = CookieEncoding.RAW, name = "sid")))
    route.cookie_params.should eq(["sid"])
  end

  it "keeps input reads in additional getter arguments" do
    route = ktor_scoped_handler(%(call.request.cookies.get(name = "sid", encoding = choose(call.request.header("X-Encoding")))))
    route.cookie_params.should eq(["sid"])
    route.header_params.should eq(["X-Encoding"])
    source = %(val app = routes("/x" bind GET to { req: Request -> req.query("changed", req.header("X-Value")) }))
    http4k = Noir::TreeSitterHttp4kExtractor.extract_routes(source).first
    http4k.query_params.should be_empty
    http4k.header_params.should eq(["X-Value"])
  end

  it "keeps comments between request receivers and named keys" do
    route = ktor_scoped_handler(<<-KT)
      call /* request */ .request /* navigation */ .header(/* key */ "X-Key")
      call.request.cookies.get(encoding = CookieEncoding.RAW, name = /* value */ "sid")
      KT
    route.header_params.should eq(["X-Key"])
    route.cookie_params.should eq(["sid"])
  end

  it "follows Ktor collection receivers through takeIf and takeUnless" do
    route = ktor_scoped_handler(%(call.parameters.takeIf { it["page"] != null }; call.request.cookies.takeUnless { it["sid"] == null }))
    route.query_params.should eq(["page"])
    route.cookie_params.should eq(["sid"])
  end

  it "keeps explicit and discarded scope parameters from binding implicit it" do
    route = ktor_scoped_handler(%(val it = call.parameters; call.request.headers.let { _ -> it["page"] }; call.request.headers.let { h -> h["X-Key"] }))
    route.query_params.should eq(["page"])
    route.header_params.should eq(["X-Key"])
  end

  it "reads Ktor inputs from a with receiver" do
    route = ktor_scoped_handler(%(with(call.request) { queryParameters["page"]; header("X-Key"); cookies["sid"] }))
    route.query_params.should eq(["page"])
    route.header_params.should eq(["X-Key"])
    route.cookie_params.should eq(["sid"])
  end

  it "reads Ktor inputs from run and apply receivers" do
    route = ktor_scoped_handler(%(call.request.run { queryParameters["page"] }; call.request.apply { headers["X-Key"] }))
    route.query_params.should eq(["page"])
    route.header_params.should eq(["X-Key"])
  end

  it "keeps lexical request captures inside scope lambdas without an implicit argument" do
    route = ktor_scoped_handler(%(val it = call.parameters; run { it["page"] }; with(other) { it["extra"] }))
    route.query_params.should eq(["page", "extra"])
  end

  it "does not retain an unrelated implicit request receiver" do
    route = ktor_scoped_handler(%(call.request.run { with(other) { queryParameters["ghost"] }; queryParameters["page"] }))
    route.query_params.should eq(["page"])
  end

  it "keeps loop iterable reads in the enclosing scope" do
    route = ktor_scoped_handler(%(for (call in load(call.parameters["source"])) { call.parameters["ghost"] }))
    route.query_params.should eq(["source"])
  end

  it "keeps executable Kotlin template reads" do
    route = ktor_scoped_handler(%q(println("page=${call.parameters["page"]}")))
    route.query_params.should eq(["page"])
    source = %q(val app = routes("/x" bind GET to { req: Request -> println("page=${req.query("page")}") }))
    Noir::TreeSitterHttp4kExtractor.extract_routes(source).first.query_params.should eq(["page"])
  end

  it "uses the last component of a qualified receive type" do
    route = ktor_scoped_handler("call.receive<models.Payload>()")
    route.receive_type.should eq("Payload")
    route.body_type.try(&.model_key).should eq("models.Payload")
  end

  it "keeps a qualified DTO named Parameters as a JSON body" do
    route = ktor_scoped_handler(%(val input = call.receive<models.Parameters>(); input["notForm"]))
    route.has_body?.should be_true
    route.body_type.try(&.model_key).should eq("models.Parameters")
    route.form_params.should be_empty
  end

  it "recognizes the qualified Ktor Parameters form type" do
    route = ktor_scoped_handler(%(val fields = call.receive<io.ktor.http.Parameters>(); fields["field"]))
    route.form_params.should eq(["field"])
    route.body_type.should be_nil
  end

  it "keeps a generic Parameters DTO from becoming a form collection" do
    route = ktor_scoped_handler(%(val input = call.receive<models.Parameters<Payload>>(); input["notForm"]))
    route.has_body?.should be_true
    route.body_type.try(&.model_key).should be_nil
    route.form_params.should be_empty
  end

  it "ignores comments in receive type names" do
    route = ktor_scoped_handler("call.receive<models /* model */ . Payload>()")
    route.receive_type.should eq("Payload")
    route.body_type.try(&.model_key).should eq("models.Payload")
  end

  it "keeps generic receive types from expanding an unrelated DTO" do
    route = ktor_scoped_handler("call.receive<List<Payload>>()")
    route.receive_type.should eq("List")
    route.body_type.try(&.model_key).should be_nil
  end

  it "excludes deferred local functions from http4k inputs" do
    source = %(val app = routes("/x" bind GET to { req: Request -> fun unused() { req.query("ghost") }; req.query("live") }))
    Noir::TreeSitterHttp4kExtractor.extract_routes(source).first.query_params.should eq(["live"])
  end

  it "hides http4k requests shadowed by loop and catch bindings" do
    source = <<-KT
      val app = routes("/x" bind GET to { req: Request ->
          for (req in requests) { req.query("loopGhost") }
          try { work() } catch (req: Throwable) { req.query("catchGhost") }
          req.query("live")
      })
      KT
    Noir::TreeSitterHttp4kExtractor.extract_routes(source).first.query_params.should eq(["live"])
  end
end
