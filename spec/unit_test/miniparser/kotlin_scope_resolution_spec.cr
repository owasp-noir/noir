require "spec"
require "../../../src/miniparsers/kotlin_ktor_route_extractor_ts"
require "../../../src/miniparsers/http4k_extractor_ts"
require "../../../src/analyzer/engines/kotlin_constant_index"

private def scoped_resources(*sources : String)
  raws = sources.to_a.flat_map { |src| Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(src) }
  Noir::TreeSitterKotlinKtorRouteExtractor.compose_resources(raws)
end

private def scoped_paths(imports : String, type : String)
  paths = scoped_resources(
    "package a\n@Resource(\"/a\") class Item",
    "package b\n@Resource(\"/b\") class Item",
    "package b.sub\n@Resource(\"/hidden\") class Hidden",
    "package b\nclass Outer {\n@Resource(\"/detail\") class Detail\n}",
  )
  source = "#{imports}\nfun Route.api() { get<#{type}> { } }"
  Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source, resource_paths: paths).map(&.path)
end

describe "Ktor file-local resource resolution" do
  it "prefers an explicit import to a wildcard" do
    scoped_paths("import b.*\nimport a.Item", "Item").should eq(["/a"])
  end

  it "prefers the current package to a wildcard" do
    scoped_paths("package a\nimport b.*", "Item").should eq(["/a"])
  end

  it "prefers an explicit import to the current package" do
    scoped_paths("package b\nimport a.Item", "Item").should eq(["/a"])
  end

  it "does not pick a wildcard winner by iteration order" do
    scoped_paths("import b.*\nimport a.*", "Item").should be_empty
    scoped_paths("import a.*\nimport a.*", "Item").should eq(["/a"])
  end

  it "does not import subpackages or flatten nested types" do
    scoped_paths("import b.*", "Hidden").should be_empty
    scoped_paths("import b.*", "Detail").should be_empty
    scoped_paths("import b.*", "Outer.Detail").should eq(["/detail"])
  end

  it "preserves an unresolved qualifier" do
    scoped_paths("import a.Item", "Missing.Item").should be_empty
  end

  it "keeps conflicting explicit imports unresolved even with a matching wildcard" do
    scoped_paths("import a.Item\nimport b.Item\nimport a.*", "Item").should be_empty
  end

  it "does not replace a non-resource explicit import with a wildcard match" do
    scoped_paths("import plain.Item\nimport a.*", "Item").should be_empty
  end

  it "expands imported outer classes including commented aliases" do
    scoped_paths("import b.Outer", "Outer.Detail").should eq(["/detail"])
    scoped_paths("import b.Outer as /* local */ O", "O.Detail").should eq(["/detail"])
  end

  it "resolves two local aliases of one type independently" do
    scoped_paths("import a.Item as First\nimport a.Item as Second", "First").should eq(["/a"])
  end

  it "keeps default-package declarations when global short aliases collide" do
    paths = scoped_resources("package a\n@Resource(\"/a\") class Item", "@Resource(\"/local\") class Item")
    paths["Item"].path.should eq("/local")
    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes("package x\nfun Route.api() { get<Item> {} }", resource_paths: paths)
    routes.should be_empty
  end

  it "does not overwrite a caller's short path table" do
    paths = {"Item" => "/custom"}
    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes("package x\nfun Route.api() { get<Item> {} }", resource_paths: paths)
    routes.map(&.path).should eq(["/custom"])
    paths.should eq({"Item" => "/custom"})
  end

  {"import a.Root as Base" => "Base", "import a.*" => "Root", "" => "a.Root?"}.each do |imports, type|
    it "composes a parent and its query keys via #{imports} #{type}" do
      paths = scoped_resources(
        "package a\n@Resource(\"/a\") class Root(val lang: String)",
        "package b\n@Resource(\"/b\") class Root",
        "package api\n#{imports}\n@Resource(\"/child\") class Child(val owner: #{type}, val limit: Int)",
      )
      paths["api.Child"].path.should eq("/a/child")
      paths["api.Child"].query_params.should eq(["lang", "limit"])
    end
  end

  it "does not use a unique but invisible resource as a constructor parent" do
    paths = scoped_resources(
      "package unrelated\n@Resource(\"/wrong\") class String",
      "package api\n@Resource(\"/search\") class Search(val term: String)",
    )
    paths["api.Search"].path.should eq("/search")
    paths["api.Search"].query_params.should eq(["term"])
  end
end

private def scoped_http4k(handler : String)
  Noir::TreeSitterHttp4kExtractor.extract_routes(%(val app = routes("/route" bind GET to { #{handler} }))).first
end

describe "http4k request receiver scopes" do
  it "ignores unrelated readers and response variables" do
    route = scoped_http4k(%(input: Request -> cache.query("sql"); response.header("Location"); other.form("f"); response.bodyString(); input.query("id")))
    route.query_params.should eq(["id"])
    route.header_params.should be_empty
    route.form_params.should be_empty
    route.has_body?.should be_false
  end

  it "tracks aliases, parenthesized reads and reassignment" do
    route = scoped_http4k(%(r -> var copy = (r); (copy).header("X"); copy = cache; copy.query("bad"); copy = r; copy.query("ok")))
    route.query_params.should eq(["ok"])
    route.header_params.should eq(["X"])
  end

  it "respects nested parameters and retains captured names" do
    route = scoped_http4k(%(r -> val source = r; xs.map { r -> r.form("bad"); source.form("ok") }; r.form("after")))
    route.form_params.should eq(["ok", "after"])
  end

  it "respects destructured and locally shadowed request names" do
    route = scoped_http4k(%(r -> xs.map { (r, y) -> r.query("bad") }; run { val r = other; r.query("local") }; r.query("real")))
    route.query_params.should eq(["real"])
  end

  it "scopes implicit it to the handler and recognizes explicit discards" do
    scoped_http4k(%(xs.map { it.query("inner") }; it.query("outer"))).query_params.should eq(["outer"])
    scoped_http4k(%(_ -> it.query("ignored"))).query_params.should be_empty
  end

  it "reads the old binding in its shadowing initializer" do
    scoped_http4k(%(req -> run { val req = req.query("key"); req.query("ghost") })).query_params.should eq(["key"])
  end

  it "passes the request through let and also while capturing it in run" do
    route = scoped_http4k(%(it.let { r -> r.query("a") }; it.also { it.query("b") }; run { it.query("c") }; cache.let { it.query("bad") }))
    route.query_params.should eq(["a", "b", "c"])
  end

  it "distinguishes body properties from writers and unrelated reads" do
    scoped_http4k(%(req -> req.body.stream)).has_body?.should be_true
    scoped_http4k(%(req -> req.body("payload"); response.body.stream)).has_body?.should be_false
  end

  it "keeps nested reads inside a setter value" do
    route = scoped_http4k(%(r -> r.header("write", r.query("source"))))
    route.header_params.should be_empty
    route.query_params.should eq(["source"])
  end

  it "allows comments between infix operands" do
    source = %(val app = routes("/ok" /* path */ bind GET to /* handler */ { it.query("q") }))
    Noir::TreeSitterHttp4kExtractor.extract_routes(source).map(&.path).should eq(["/ok"])
  end
end

describe Analyzer::Kotlin::ConstantIndex do
  it "finds aliased and short template references even when comments require masking" do
    index = Analyzer::Kotlin::ConstantIndex.new
    index.add("project", "package api", {"api.Paths.ROOT" => "/api", "api.END" => "users"})
    index.finalize
    source = <<-KT
      package api
      import api.Paths as P
      // ignore unrelated declarations
      val url = """${P.ROOT}/$END"""
      KT
    constants = index.for_source("project", source, {} of String => String)
    constants["P.ROOT"]?.should eq("/api")
    constants["END"]?.should eq("users")
  end
end
