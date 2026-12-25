require "spec"
require "../../../src/miniparsers/kotlin_ktor_route_extractor_ts"
require "../../../src/miniparsers/http4k_extractor_ts"

private def ktor_handler(body : String)
  Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes("fun Route.api() {\npost(\"/test\") {\n#{body}\n}\n}").first
end

describe "Kotlin route constant boundaries" do
  it "keeps http4k raw and escaped paths and rejects transformed prefixes" do
    source = <<-'KT'
      object Paths {
          const val RAW = """/raw/\d"""
          const val TITLE = "/title/\"quoted\""
          val DYNAMIC = "/wrong" + load()
          val TRANSFORM = "/WRONG".lowercase()
      }
      val app = routes(
          Paths.RAW bind GET to handler,
          Paths.TITLE bind GET to handler,
          Paths.DYNAMIC bind GET to handler,
          Paths.TRANSFORM bind GET to handler
      )
      KT
    Noir::TreeSitterHttp4kExtractor.extract_routes(source).map(&.path).should eq([%q(/raw/\d), %(/title/"quoted")])
  end

  it "preserves outer ownership after nested http4k constants" do
    source = <<-KT
      object Paths {
          object Nested { const val V = "/v2" }
          const val USERS = Nested.V + "/users"
      }
      val app = routes(Paths.USERS bind GET to handler)
      KT
    Noir::TreeSitterHttp4kExtractor.extract_routes(source).map(&.path).should eq(["/v2/users"])
  end

  it "continues declarations across a newline after the assignment or plus" do
    source = <<-KT
      package api
      object Paths {
          const val ROOT: String =
              /* 설명 */ "/한글"
          const val USERS = ROOT + // first
              "/users" +
              "/all"; const val NEXT = "/next"
      }
      KT
    constants = Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(source)
    constants["api.Paths.USERS"]?.should eq("/한글/users/all")
    constants["Paths.NEXT"]?.should eq("/next")
  end

  it "preserves multiline raw string contents and ignores declarations in them" do
    source = <<-KT
      object P {
          const val TEXT = """first
      // not a comment
      val FAKE = "/ghost"
      last"""; const val NEXT = "/real"
      }
      KT
    constants = Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(source)
    constants["P.TEXT"]?.should eq("first\n// not a comment\nval FAKE = \"/ghost\"\nlast")
    constants.has_key?("FAKE").should be_false
    constants["P.NEXT"]?.should eq("/real")
  end

  it "rejects continued runtime transformations and incomplete expressions" do
    source = <<-KT
      val WRONG = "/ghost"
          // comment
          .lowercase()
      const val CALL = "/ghost" +
          buildPath()
      const val NEXT = "/next"
      KT
    Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(source).should eq({"NEXT" => "/next"})
  end

  it "preserves escaped dollars through repeated constant expansion and concatenation" do
    source = <<-'KT'
      const val ID = "wrong"
      const val ROOT = "/\$ID"
      const val PATH = ROOT + "/\u0024ID" + "/${'$'}ID" + "/$ID"
      fun Route.api() { get(PATH) {} }
      KT
    Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source).map(&.path).should eq(["/$ID/$ID/$ID/wrong"])
  end

  it "renders literal dollar expressions in inline Ktor, http4k and Spring strings" do
    text = %q("/${'$'}items")
    Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes("fun Route.api() { get(#{text}) {} }").map(&.path).should eq(["/$items"])
    Noir::TreeSitterHttp4kExtractor.extract_routes("val app = routes(#{text} bind GET to handler)").map(&.path).should eq(["/$items"])
    Noir::TreeSitterKotlinRouteExtractor.extract_routes("class C {\n@GetMapping(#{text})\nfun run() = 1\n}").map(&.path).should eq(["/$items"])
  end
end

describe "Ktor request bindings" do
  it "replaces a request alias after a direct assignment" do
    route = ktor_handler(<<-KT)
      var params = call.request.queryParameters
      params["before"]
      params = /* form */ call.receiveParameters()
      params["after"]
      KT
    route.query_params.should eq(["before"])
    route.form_params.should eq(["after"])
  end

  it "clears a stale alias after a non-request assignment" do
    route = ktor_handler(<<-KT)
      var params = call.request.queryParameters
      params = localParameters()
      params["ghost"]
      KT
    route.query_params.should be_empty
  end

  it "does not rebind a local when assigning an object property" do
    route = ktor_handler(<<-KT)
      val input = call.request.headers
      state.input = call.request.queryParameters
      input["X-Token"]
      KT
    route.header_params.should eq(["X-Token"])
    route.query_params.should be_empty
  end

  it "shadows a collection in lambda parameters and restores it after the lambda" do
    route = ktor_handler(<<-KT)
      val params = call.parameters
      rows.forEach { params -> params["ghost"] }
      pairs.forEach { (params, other) -> params["alsoGhost"] }
      params["live"]
      KT
    route.query_params.should eq(["live"])
  end

  it "follows a parenthesized input and a forwarded request object" do
    route = ktor_handler(<<-KT)
      val request = call.request
      val params = (request.queryParameters)
      val page = (params)["q"]
      request.header("X-Read")
      request.cookies["session"]
      KT
    route.query_params.should eq(["q"])
    route.header_params.should eq(["X-Read"])
    route.cookie_params.should eq(["session"])
  end

  it "ignores comments between members of request chains" do
    route = ktor_handler(%(call /* a */ .request /* b */ .headers["X-Trace"]))
    route.header_params.should eq(["X-Trace"])
  end

  it "ignores keys made from runtime templates and unrelated argument values" do
    route = ktor_handler(<<-KT)
      call.parameters["page-$id"]
      call.request.headers.get("prefix-${key}")
      call.parameters.get(dynamicKey, "fallback")
      call.request.cookies.get(name = "sid")
      KT
    route.query_params.should be_empty
    route.header_params.should be_empty
    route.cookie_params.should eq(["sid"])
  end

  it "keeps typed, inferred, text and form reads distinct" do
    inferred = ktor_handler("val user: User = call.receive()")
    inferred.has_body?.should be_true
    inferred.receive_type.should be_nil
    ktor_handler("call.receiveNullable<User>()").receive_type.should eq("User")
    ktor_handler("call.receiveText()").has_body?.should be_true
    form = ktor_handler(%(call.receive<Parameters>()["q"]))
    form.has_body?.should be_false
    form.form_params.should eq(["q"])
    ktor_handler("log.info(\"no body\")").has_body?.should be_false
  end
end

describe "Kotlin input precision" do
  it "distinguishes http4k setters from reads and keeps static keys once" do
    source = <<-KT
      val app = routes("/test" bind GET to { req: Request ->
          req.header("X-Write", "value")
          req.query("write", "value")
          req.body("out")
          req.query("page-$id")
          req.header(/* read */ "X-Read")
          req.header("X-Read")
          req.query("page")
          req.query("page")
      })
      KT
    route = Noir::TreeSitterHttp4kExtractor.extract_routes(source).first
    route.query_params.should eq(["page"])
    route.header_params.should eq(["X-Read"])
    route.has_body?.should be_false
  end

  it "keeps outer bindings after conditional assignments and lambda shadowing" do
    route = ktor_handler(<<-KT)
      var params = call.parameters
      if (useLocal) params = localParameters()
      rows.forEach { call -> call.request.headers["X-Phantom"] }
      params["live"]
      call.request.headers["X-Live"]
      KT
    route.query_params.should eq(["live"])
    route.header_params.should eq(["X-Live"])
  end

  it "follows call and request aliases through a reassignment" do
    route = ktor_handler(<<-KT)
      val context = call
      var params = context.request.queryParameters
      params["first"]
      params = context.receive<Parameters>()
      params.getOrFail("second")
      KT
    route.query_params.should eq(["first"])
    route.form_params.should eq(["second"])
    route.has_body?.should be_false
  end

  it "does not turn escaped backslashes into escaped dollars" do
    source = %q(const val VALUE = "name"; const val PATH = "/\\$VALUE/\$VALUE"; fun Route.api() { get(PATH) {} })
    Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source).map(&.path).should eq([%q(/\name/$VALUE)])
  end

  it "keeps interpolation boundaries between concatenated literals" do
    source = <<-KT
      const val ROOT = "/v"
      const val ROOT2 = "/other"
      const val PATH = "$ROOT" + "2"
      KT
    Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(source)["PATH"].should eq("/v2")
  end

  it "bounds template expansion in UTF-8 bytes" do
    constants = {"WORD" => "가" * 1000, "PATH" => "$WORD$WORD"}
    Noir::TreeSitterKotlinRouteExtractor.expand_constant_interpolations(constants)["PATH"].should eq("$WORD$WORD")
  end

  it "preserves live declarations after an overlong unfinished initializer" do
    source = "const val INVALID =\n" + "\n" * 70 + "const val VALID = \"/ok\""
    Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(source).should eq({"VALID" => "/ok"})
  end

  it "keeps Unicode offsets, code after division and the last unterminated line comment" do
    comment = "// " + "설명" * 1100
    source = "val ratio = total / count #{comment}\nval live = 1 // 끝"
    expected = "val ratio = total / count #{" " * comment.size}\nval live = 1     "
    Noir::KotlinSourceMask.visible(source).should eq(expected)
    Noir::KotlinSourceMask.code_only(source).should eq(expected)
  end
end
