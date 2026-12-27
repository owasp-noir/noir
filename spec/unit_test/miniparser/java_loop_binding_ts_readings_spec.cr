require "spec"
require "../../../src/miniparsers/java_loop_binding_ts"

# Values of the argument of the `use(...)` call in `body`, wrapped in a class.
private def use_values(body : String, header = "") : Array(String)?
  each_use(body, header) do |root, source, argument, site|
    leaf = ->(name : LibTreeSitter::TSNode) { "<#{Noir::TreeSitter.node_text(name, source)}>".as(String?) }
    Noir::JavaLoopBinding.readings(root, source, argument, site, leaf).try(&.map(&.value))
  end
end

private def bound?(body : String, header = "") : Bool?
  each_use(body, header) { |_, source, argument, _| Noir::JavaLoopBinding.scope_bound?(argument, source) }
end

private def each_use(body : String, header : String, &)
  source = "class C {\n#{header}\nvoid m(String given) { #{body} }\n}\n"
  result = nil
  Noir::TreeSitter.parse_java(source) do |root|
    call = nil
    Noir::TreeSitter.walk(root) do |node|
      next unless Noir::TreeSitter.node_type(node) == "method_invocation"
      call = node if Noir::TreeSitter.field(node, "name").try { |name| Noir::TreeSitter.node_text(name, source) } == "use"
    end
    found = call.not_nil!
    argument = Noir::TreeSitter.first_named_arg(Noir::TreeSitter.field(found, "arguments").not_nil!).not_nil!
    result = yield root, source, argument, LibTreeSitter.ts_node_start_byte(found).to_i
  end
  result
end

describe "Noir::JavaLoopBinding.readings" do
  it "joins literals with the loop variable" do
    use_values(%(for (String p : List.of("a", "b")) use("/x/" + p + "/y");)).should eq(["/x/a/y", "/x/b/y"])
  end

  it "takes one element per iteration for a variable used twice" do
    use_values(%(for (String p : List.of("a", "b")) use("/" + p + "/" + p);)).should eq(["/a/a", "/b/b"])
  end

  it "crosses nested loops" do
    use_values(%(for (String p : List.of("a", "b")) for (String q : T) use("/" + p + q);), %(String[] T = {"1", "2"};))
      .should eq(["/a1", "/a2", "/b1", "/b2"])
  end

  it "follows a local alias and record components of the same element" do
    use_values(%(for (String p : List.of("a", "b")) { String path = "/" + p; use(path); })).should eq(["/a", "/b"])
    use_values(%(for (R r : List.of(new R("a", "1"), new R("b", "2"))) use("/" + r.x() + r.y());), "record R(String x, String y) {}")
      .should eq(["/a1", "/b2"])
  end

  it "asks the leaf for names this file does not declare" do
    use_values(%(for (String p : List.of(Paths.A, B)) use(p);)).should eq(["<Paths.A>", "<B>"])
  end

  it "ignores the branches of a lambda that does not hold the call" do
    use_values(%(for (String p : List.of("a")) use("/" + p).handler(rc -> { if (rc.x()) return; rc.end(); });)).should eq(["/a"])
  end

  it "does not read a call an iteration may not reach" do
    use_values(%(for (String p : List.of("a")) { if (p.isEmpty()) continue; use(p); })).should be_nil
    use_values(%(for (String p : List.of("a")) opt.ifPresent(o -> { if (o) return; use(p); });)).should be_nil
    use_values(%(for (String p : List.of("a")) for (String q : load()) use(p);)).should be_nil
    use_values(%(for (String p : List.of("a")) while (more()) use(p);)).should be_nil
    use_values(%(for (String p : List.of("a")) try { check(p); use(p); } catch (Exception e) { log(e); })).should be_nil
  end

  it "does not read a local or loop variable stepped by ++ or --" do
    use_values(%(char v = '0'; v++; use("/" + v);)).should be_nil
    use_values(%(char v = '0'; use("/" + v); --v;)).should be_nil
    use_values(%(for (char c : new char[] {'a', 'b'}) { c++; use("/" + c); })).should be_nil
    use_values(%(char v = '0'; i++; use("/" + v);)).should eq(["/0"])
  end

  it "does not read a call a short-circuit operator may skip" do
    use_values(%(for (String p : List.of("a", "b")) { boolean ok = p.equals("a") && use(p); })).should be_nil
    use_values(%(for (String p : List.of("a", "b")) { boolean ok = p.equals("a") || use(p); })).should be_nil
    use_values(%(for (String p : List.of("a", "b")) { boolean ok = use(p) && p.equals("a"); })).should eq(["a", "b"])
  end

  it "does not read a parameter, a reassigned local or a call on the variable" do
    use_values(%(use("/" + given);), %(String given = "field";)).should be_nil
    use_values(%(String p = "/a"; p = load(); use(p);)).should be_nil
    use_values(%(for (String p : List.of("a")) use(p.toLowerCase());)).should be_nil
    use_values(%(use('a' + 'b');)).should be_nil
    use_values(%(char v = '0'; use("/" + (v + v));)).should be_nil
  end
end

describe "Noir::JavaLoopBinding.scope_bound?" do
  it "tells loop variables, locals and parameters from fields" do
    header = %(static final String BASE = "/b";)
    bound?(%(use(BASE + "/x");), header).should be_false
    bound?(%(use("/x" + Paths.BASE);)).should be_false
    bound?(%(use("/x" + given);)).should be_true
    bound?(%(String BASE = load(); use(BASE);), header).should be_true
    bound?(%(for (String BASE : load()) use(BASE);), header).should be_true
  end

  it "tells names of a loop from other scoped names" do
    looped = ->(body : String) { each_use(body, "") { |_, source, argument, _| Noir::JavaLoopBinding.scope_bound?(argument, source, in_loop: true) } }
    looped.call(%(for (String p : load()) use("/" + p);)).should be_true
    looped.call(%(load().forEach(p -> use(p));)).should be_true
    looped.call(%(while (more()) { String p = next(); use(p); })).should be_true
    looped.call(%(for (String p : load()) use(given);)).should be_false
    looped.call(%(run(p -> use(p));)).should be_false
  end

  it "sees a local captured by an anonymous class" do
    bound?(%(for (String BASE : load()) run(new Task() { void go() { use(BASE); } });), %(String BASE = "/b";)).should be_true
  end
end
