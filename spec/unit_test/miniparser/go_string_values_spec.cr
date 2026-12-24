require "spec"
require "../../../src/miniparsers/go_route_extractor_ts"

private def string_routes(body : String)
  Noir::TreeSitterGoRouteExtractor.extract_routes("package main\nfunc main() {\n#{body}\n}").map(&.path)
end

describe "Go route string values" do
  it "pairs every constant with its own expression" do
    string_routes(%(const a, b = "/a", "/b"; r.GET(a, h); r.GET(b, h))).should eq(["/a", "/b"])
  end

  it "pairs every variable with its own expression" do
    string_routes(%(var a, b string = "/a", "/b"; r.GET(a, h); r.GET(b, h))).should eq(["/a", "/b"])
  end

  it "pairs every short declaration with its own expression" do
    string_routes(%(a, b := "/a", "/b"; r.GET(a, h); r.GET(b, h))).should eq(["/a", "/b"])
  end

  it "pairs every assignment with its own expression" do
    string_routes(%(var a, b string; a, b = "/a", "/b"; r.GET(a, h); r.GET(b, h))).should eq(["/a", "/b"])
  end

  it "does not publish blank identifiers as route values" do
    values = Noir::TreeSitterGoRouteExtractor.extract_string_values(%(package main\nvar _, live = "/discard", "/live"))
    values.should eq({"live" => "/live"})
  end

  it "repeats the previous expression in an implicit constant spec" do
    string_routes("const (\n a = \"/a\"\n b\n c\n)\nr.GET(c, h)").should eq(["/a"])
  end

  it "repeats every expression in an implicit constant spec" do
    string_routes("const (\n a, b = \"/a\", \"/b\"\n c, d\n)\nr.GET(c, h); r.GET(d, h)").should eq(["/a", "/b"])
  end

  it "skips comments in the names and expressions of declarations" do
    string_routes(%(a, /* label */ b := /* first */ "/a", /* second */ "/b"; r.GET(a, h); r.GET(b, h))).should eq(["/a", "/b"])
  end

  it "leaves multi-return calls unread instead of guessing a value" do
    string_routes(%(a, b := choose("/a"); r.GET(a, h); r.GET(b, h))).should be_empty
  end

  it "does not interpret compound assignment as a literal replacement" do
    string_routes(%(p := "/a"; p += "/a"; r.GET(p, h))).should be_empty
  end

  it "retains copied strings after the original variable changes" do
    string_routes(%(p := "/a"; q := p + "/q"; p = "/b"; r.GET(q, h))).should eq(["/a/q"])
  end

  it "keeps independent paths when another name is ambiguous" do
    string_routes(%(p := "/a"; p = "/b"; q := "/q"; r.GET(q, h))).should eq(["/q"])
  end

  it "resolves forward references independently of declaration order" do
    source = "package main\nconst c = b + \"/c\"\nconst b = a + \"/b\"\nconst a = \"/a\"\nfunc main() { r.GET(c, h) }"
    Noir::TreeSitterGoRouteExtractor.extract_routes(source).map(&.path).should eq(["/a/b/c"])
  end

  it "terminates on unresolved cycles while retaining independent values" do
    source = "package main\nvar a = b\nvar b = a\nconst c = \"/c\""
    Noir::TreeSitterGoRouteExtractor.extract_string_values(source).should eq({"c" => "/c"})
  end

  it "drops carriage returns inside raw string literals as Go does" do
    string_routes("r.GET(`/ra\rw`, h)").should eq(["/raw"])
  end

  it "cleans dot segments in path.Join" do
    string_routes(%(r.GET(path.Join("/api", "../v2", ".", "users"), h))).should eq(["/v2/users"])
  end

  it "exports every constant without borrowing a local with the same name" do
    source = "package routes\nconst A, B = \"/a\", \"/b\"\nfunc unrelated() { A := \"/local\"; _ = A }"
    Noir::TreeSitterGoRouteExtractor.extract_string_exports(source).should eq({"routes.A" => "/a", "routes.B" => "/b"})
  end
end

describe "Go route string dependency boundaries" do
  it "does not confuse a selector field with an ambiguous local name" do
    source = "package main\nfunc main() { Base := \"/a\"; Base = \"/b\"; p := paths.Base + \"/item\"; r.GET(p, h) }"
    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source, string_seed: {"paths.Base" => "/pkg"})
    routes.map(&.path).should eq(["/pkg/item"])
  end

  it "carries unread wrapper evidence through dependent names" do
    source = "package main\nfunc main() { a := Base(\"/api\"); b := a + \"/item\"; r.GET(b, h) }"
    values = {
      "Base()"                                                   => Noir::TreeSitterGoRouteExtractor::WRAPPER_ARG,
      "#{Noir::TreeSitterGoRouteExtractor::UNREAD_PREFIX}Base()" => "",
      Noir::TreeSitterGoRouteExtractor::UNREAD_WRAPPERS          => "",
    }
    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source, string_seed: values)
    routes.map { |route| {route.path, route.prefix_heuristic?} }.should eq([{"/api/item", true}])
  end
end

private def timed_string_aliases(size : Int32) : Time::Span
  source = String.build do |io|
    io << "package main\n"
    size.times { |i| io << "const p#{i} = p#{i + 1}\n" }
    io << "const p#{size} = \"/ready\"\n"
  end
  GC.collect
  elapsed = Time.measure do
    values = Noir::TreeSitterGoRouteExtractor.extract_string_values(source)
    values.size.should eq(size + 1)
    values["p0"].should eq("/ready")
  end
  elapsed
end

describe "Go route string dependency scaling" do
  it "resolves reverse alias chains without repeated whole-tree walks" do
    small = large = Time::Span::MAX
    5.times do
      small = {small, timed_string_aliases(200)}.min
      large = {large, timed_string_aliases(1600)}.min
    end
    # 8x the aliases: the former full-tree fixed-point loop approaches
    # 64x the work. Leave ample room for scheduling and collection noise.
    (large / {small, 1.millisecond}.max).should be < 22.0
  end
end

describe "Go route string writes" do
  it "leaves an unread reassignment out instead of retaining its old value" do
    string_routes(%(p := "/old"; p = runtimePath(); r.GET(p, h))).should be_empty
  end

  it "leaves parallel remapping unread instead of keeping a stale tuple member" do
    string_routes(%(a, b := "/a", "/b"; a, b = b, a; r.GET(b, h))).should be_empty
  end

  it "settles forward constants before rejecting unread writes" do
    source = "package main\nvar p = \"/same\"\nfunc init() { p = Tail }\nconst Tail = \"/same\"\nfunc main() { r.GET(p, h) }"
    Noir::TreeSitterGoRouteExtractor.extract_routes(source).map(&.path).should eq(["/same"])
  end

  it "retains a copied string when its original name is assigned an unread value" do
    string_routes(%(p := "/old"; q := p + "/copy"; p = runtimePath(); r.GET(q, h); r.GET(p, h))).should eq(["/old/copy"])
  end
end

private def string_fact_allocations(source : String) : UInt64
  before = GC.stats.total_bytes
  values = Noir::TreeSitterGoRouteExtractor.extract_string_values(source)
  used = GC.stats.total_bytes - before
  values.should be_empty
  used
end

describe "Go route string non-string initializers" do
  it "keeps dependency overhead bounded for function-valued initializers" do
    calls = "sink(read(42))\n" * 2000
    declaration = "package main\nfunc unrelated() {\n#{calls}}\n"
    literal = "package main\nvar unrelated = func() {\n#{calls}}\n"
    string_fact_allocations(declaration)
    string_fact_allocations(literal)
    declaration_bytes = literal_bytes = UInt64::MAX
    3.times do
      declaration_bytes = {declaration_bytes, string_fact_allocations(declaration)}.min
      literal_bytes = {literal_bytes, string_fact_allocations(literal)}.min
    end
    # The variable itself has constant overhead. Its function body cannot
    # yield a string fact, so its calls need no dependency-index entries.
    literal_bytes.should be <= declaration_bytes + 64 * 1024
  end
end
