require "spec"
require "../../../src/miniparsers/java_loop_binding_ts"

# Values `expression` takes at the `@USE` marker of `body`, wrapped in a class.
private def loop_values(body : String, expression : String, header = "") : Array(String)?
  source = "class C {\n#{header}\n#{body}\n}\n"
  position = source.byte_index("@USE").not_nil!
  values = nil
  Noir::TreeSitter.parse_java(source) do |root|
    values = Noir::JavaLoopBinding.element_values(root, source, position, expression)
  end
  values
end

describe Noir::JavaLoopBinding do
  it "reads a brace-less for-each over an inline list" do
    loop_values(%(void m() { for (String p : List.of("/a", "/b")) use(p, "@USE"); }), "p")
      .should eq([%("/a"), %("/b")])
  end

  it "reads forEach and stream().forEach over a local table" do
    loop_values(%(void m() { List<String> t = Arrays.asList("/a", X); t.forEach(p -> use(p, "@USE")); }), "p")
      .should eq([%("/a"), "X"])
    loop_values(%(void m() { Set.of("/s").stream().forEach((q) -> use(q, "@USE")); }), "q").should eq([%("/s")])
  end

  it "reads a field array table and an array creation" do
    loop_values(%(void m() { for (String p : T) { use(p, "@USE"); } }), "p", %(static final String[] T = {"/x", "/y"};))
      .should eq([%("/x"), %("/y")])
    loop_values(%(void m() { for (String p : new String[]{"/n"}) { use(p, "@USE"); } }), "p").should eq([%("/n")])
  end

  it "maps a record accessor to the constructor argument" do
    header = %(record R(String label, String base) {})
    loop_values(%(void m() { for (R r : List.of(new R("a", "/a"), new R("b", B))) { use(r.base(), "@USE"); } }), "r.base()", header)
      .should eq([%("/a"), "B"])
  end

  it "does not read a record that overrides the accessor or is declared twice" do
    overridden = %(record R(String base) { public String base() { return "/v2" + base; } })
    loop_values(%(void m() { for (R r : List.of(new R("/a"))) { use(r.base(), "@USE"); } }), "r.base()", overridden).should be_nil
    twice = %(record R(String base) {} class D { record R(String other, String base) {} })
    loop_values(%(void m() { for (R r : List.of(new R("/a"))) { use(r.base(), "@USE"); } }), "r.base()", twice).should be_nil
  end

  it "keeps each method's own binding for the same names" do
    body = %(void a() { List<String> t = List.of("/red"); for (String p : t) { use(p); } } ) +
           %(void b() { List<String> t = List.of("/blue"); for (String p : t) { use(p, "@USE"); } })
    loop_values(body, "p").should eq([%("/blue")])
  end

  it "treats a parameter that shadows a field table as unknown" do
    header = %(private final List<String> t = List.of("/legacy");)
    loop_values(%(void m(List<String> t) { t.forEach(p -> use(p, "@USE")); }), "p", header).should be_nil
    loop_values(%(void m(String[] t) { for (String p : t) { use(p, "@USE"); } }), "p", header).should be_nil
  end

  it "prefers a local over a same-named field" do
    header = %(private final List<String> t = List.of("/field");)
    loop_values(%(void m() { List<String> t = List.of("/local"); for (String p : t) { use(p, "@USE"); } }), "p", header)
      .should eq([%("/local")])
  end

  it "does not read a reassigned loop variable or table" do
    loop_values(%(void m() { for (String p : List.of("/a")) { p = p + "/x"; use(p, "@USE"); } }), "p").should be_nil
    loop_values(%(void m() { List<String> t = List.of("/a"); t = load(); for (String p : t) { use(p, "@USE"); } }), "p").should be_nil
    loop_values(%(void m() { for (String p : T) { use(p, "@USE"); } } void n() { T[0] = "/z"; }), "p", %(static String[] T = {"/x"};)).should be_nil
  end

  it "does not read a table from a call, a stream pipeline or a non-loop lambda" do
    loop_values(%(void m() { for (String p : load()) { use(p, "@USE"); } }), "p").should be_nil
    loop_values(%(void m() { List.of("/a").stream().map(x -> x).forEach(p -> use(p, "@USE")); }), "p").should be_nil
    loop_values(%(void m() { route().path(p -> use(p, "@USE")); }), "p").should be_nil
  end

  it "does not read a loop whose body can skip an element" do
    loop_values(%(void m() { for (String p : List.of("/k", "/s")) { if (p.equals("/s")) continue; use(p, "@USE"); } }), "p").should be_nil
    loop_values(%(void m() { List.of("/k").forEach(p -> { if (x) return; use(p, "@USE"); }); }), "p").should be_nil
    loop_values(%(void m() { for (String p : List.of("/k")) { use(x ? p : q, "@USE"); } }), "p").should be_nil
  end

  it "does not read a table the scope may change in place" do
    loop_values(%(void m() { List<String> t = Arrays.asList("/old"); t.set(0, "/new"); for (String p : t) { use(p, "@USE"); } }), "p").should be_nil
    loop_values(%(void m() { List<String> t = Arrays.asList("/a"); fill(t); for (String p : t) { use(p, "@USE"); } }), "p").should be_nil
    loop_values(%(void m() { List<String> t = Arrays.asList("/a"); List<String> u = t; for (String p : t) { use(p, "@USE"); } }), "p").should be_nil
    loop_values(%(void m() { String[] t = {"/a"}; t[0] = "/b"; for (String p : t) { use(p, "@USE"); } }), "p").should be_nil
  end
end
