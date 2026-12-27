require "spec"
require "../../../src/miniparsers/http4k_extractor_ts"

private alias Http4kParser = Noir::TreeSitterHttp4kExtractor

private def contract_paths(body : String, prefix = "")
  helpers = Http4kParser.extract_contract_route_functions(<<-KT)
    fun read() = "/read" bindContract GET to handler
    fun write() = "/write" bindContract POST to handler
    KT
  source = %(const val ROOT = "/v1"\nval api = #{prefix}contract {\n#{body}\n})
  Http4kParser.extract_routes(source, contract_routes: helpers).map(&.path)
end

describe "http4k contract assignments" do
  it "ignores comments and raw string examples" do
    contract_paths(<<-KT).should eq(["/read"])
      // routes += write()
      /* descriptionPath = "/fake" */
      val example = """routes += write()"""
      routes += read()
      KT
  end

  it "requires the contract receiver" do
    contract_paths(%(other.routes += write(); other.descriptionPath = "/bad"; this.routes += read())).should eq(["/read"])
  end

  it "resolves constant description paths and additions" do
    contract_paths(%(descriptionPath = ROOT + "/spec")).should eq(["/v1/spec"])
  end

  it "uses only the final description assignment" do
    contract_paths(%(descriptionPath = "/old"; descriptionPath = "/new")).should eq(["/new"])
  end

  it "reads parenthesized helper calls across comments" do
    contract_paths(%(routes /* note */ += (read()))).should eq(["/read"])
  end

  it "recovers list registrations without indexing arbitrary call arguments" do
    contract_paths(%(routes += listOf(read(), write()); log(read()))).should eq(["/read", "/write"])
  end

  it "applies a direct bind to both docs and routes" do
    contract_paths(%(descriptionPath = "/docs"; routes += read()), %("/api" bind )).should eq(["/api/docs", "/api/read"])
  end

  it "ignores nested lambdas outside the contract receiver" do
    contract_paths(%(callback { routes += write() }; routes += read())).should eq(["/read"])
  end

  it "reads inline contract handlers outside routes calls" do
    source = %(val app = contract { routes += "/items" meta { summary = "ok" } bindContract GET to { it.query("q") } })
    routes = Http4kParser.extract_routes(source)
    routes.map { |r| {r.path, r.query_params} }.should eq([{"/items", ["q"]}])
  end

  it "does not promote unused inline declarations to registrations" do
    source = %(val app = routes(contract { val unused = "/dead" bindContract GET to handler }))
    Http4kParser.extract_routes(source).should be_empty
  end
end

describe "http4k binding boundaries" do
  it "unwraps both sides of a parenthesized binding" do
    source = %(val app = routes(("/x" bind (Method.GET)) to handler))
    Http4kParser.extract_routes(source).map(&.path).should eq(["/x"])
  end

  it "retains a parenthesized router's prefix" do
    source = %(val app = "/api" bind (routes("/x" bind GET to handler)))
    Http4kParser.extract_routes(source).map(&.path).should eq(["/api/x"])
  end

  it "keeps unknown prefixes from becoming root routes" do
    source = %(val app = routes(dynamic() bind routes("/ghost" bind GET to handler), "/live" bind GET to handler))
    Http4kParser.extract_routes(source).map(&.path).should eq(["/live"])
  end

  it "requires a bare verb pair to be a route argument" do
    source = %(val app = routes(filter(mapOf(GET to value)).then(handler), GET to handler))
    Http4kParser.extract_routes(source).map(&.path).should eq(["/"])
  end

  it "does not infer a mounted router from an incomplete bind" do
    mounts = [] of Http4kParser::Mount
    Http4kParser.extract_routes(%(val app = routes("/x" bind GET)), mounts: mounts)
    mounts.should be_empty
  end

  it "reads imported verb aliases without conflating files" do
    source = %(val app = routes("/x" bind Fetch to handler))
    Http4kParser.extract_routes("import org.http4k.core.Method.GET as Fetch\n#{source}").map(&.verb).should eq(["GET"])
    Http4kParser.extract_routes(source).should be_empty
  end

  it "supports aliases of the Method type and fully qualified methods" do
    source = <<-KT
      import org.http4k.core.Method as M
      val app = routes("/a" bind M.POST to h, "/b" bind org.http4k.core.Method.GET to h)
      KT
    Http4kParser.extract_routes(source).map(&.verb).should eq(["POST", "GET"])
  end

  it "rejects unrelated enum members even when a verb import is commented out" do
    source = %(// import org.http4k.core.Method as Other\nval app = routes("/x" bind Other.GET to h))
    Http4kParser.extract_routes(source).should be_empty
  end
end

describe "http4k request readers" do
  it "reads repeated query values and cookies" do
    route = Http4kParser.extract_routes(%(val app = routes("/q" bind GET to { req -> req.queries("tag"); req.cookie("sid"); req.cookie("sid") }))).first
    route.query_params.should eq(["tag"])
    route.cookie_params.should eq(["sid"])
  end

  it "rejects cookie writes and preserves nested reads" do
    route = Http4kParser.extract_routes(%(val app = routes("/q" bind GET to { req -> req.cookie(Cookie("out", req.header("X"))); req.cookie("out", "v") }))).first
    route.cookie_params.should be_empty
    route.header_params.should eq(["X"])
  end

  it "uses a unique top-level Request function even when declared later" do
    source = <<-KT
      val app = routes("/r" bind POST to ::save)
      fun save(input: org.http4k.core.Request): Response {
          val copy = input
          copy.form("name")
          input.header("X")
          val data = input.bodyString()
          return Response(OK)
      }
      KT
    route = Http4kParser.extract_routes(source, include_callees: true).first
    route.form_params.should eq(["name"])
    route.header_params.should eq(["X"])
    route.has_body?.should be_true
    route.callees.should contain({"input.header", 5})
    route.line.should eq(0)
  end

  it "reads an expression body once per route without merging parameters" do
    source = <<-KT
      fun read(r: Request) = lookup(r.query("page"), cache.query("bad"))
      val app = routes("/a" bind GET to ::read, "/b" bind GET to ::read, "/c" bind GET to service::read)
      KT
    Http4kParser.extract_routes(source).map(&.query_params).should eq([["page"], ["page"], [] of String])
  end

  it "does not guess overloaded or wrong-type handler bodies" do
    source = <<-KT
      fun read(r: Request) = find(r.query("wrong"))
      fun read(r: Custom) = find(r.query("other"))
      fun save(r: other.Request) = find(r.query("bad"))
      val app = routes("/a" bind GET to ::read, "/b" bind POST to ::save)
      KT
    Http4kParser.extract_routes(source).flat_map(&.query_params).should be_empty
  end
end

describe "http4k contract control flow" do
  it "retains conditional assignments and comment-separated receivers" do
    contract_paths(%(if (enabled) { this /* scope */ . routes += read() }; when (v) { 1 -> routes += write() })).should eq(["/read", "/write"])
  end

  it "reads a lambda passed inside parentheses" do
    source = %(val api = contract({ descriptionPath = "/docs" }))
    Http4kParser.extract_routes(source).map(&.path).should eq(["/docs"])
  end

  it "does not index normal bindings from a contract example in a comment" do
    source = %(fun routesForUi() = routes("/ui" bind GET to h) /* bindContract */)
    Http4kParser.extract_contract_route_functions(source).should be_empty
  end
end
