require "spec"
require "../../../src/miniparsers/csharp_iteration_scopes"

private def scopes(source : String)
  Noir::CSharpIterationScopes.parse(Noir::CSharpLexer.new(source))
end

private def body_text(source : String, scope : Noir::CSharpIterationScopes::Scope) : String
  source[scope.body].strip
end

describe Noir::CSharpIterationScopes do
  it "reads a foreach with a braced body" do
    source = "foreach (var name in names)\n{\n    a(name);\n}\nb();"
    found = scopes(source)
    found.size.should eq(1)
    found[0].name.should eq("name")
    found[0].collection.should eq("names")
    found[0].start.should eq(0)
    body_text(source, found[0]).should eq("{\n    a(name);\n}")
  end

  it "ends a single-statement body at its semicolon, through nested loops" do
    source = "foreach (string t in new[] { \"a;\" })\n  foreach (var k in Kinds.All)\n    a(t, k);\nb();"
    outer, inner = scopes(source)
    {outer.name, outer.collection}.should eq({"t", "new[] { \"a;\" }"})
    {inner.name, inner.collection}.should eq({"k", "Kinds.All"})
    outer.body.end.should eq(inner.body.end)
    body_text(source, inner).should eq("a(t, k);")
    source[outer.body].should_not contain("b()")
  end

  it "reads a ForEach lambda with its receiver" do
    source = "x();\nnew List<string> { \"la\", \"lb\" }.ForEach(r => a(r));\nreturn names.ForEach((string n) => b(n));"
    first, second = scopes(source)
    {first.name, first.collection}.should eq({"r", "new List<string> { \"la\", \"lb\" }"})
    source[first.body].should eq("(r => a(r))")
    {second.name, second.collection}.should eq({"n", "names"})
  end

  it "marks a body that may skip an element, not a handler's own control flow" do
    skip, handler, lambda = scopes(<<-CS)
      foreach (var n in ns) { if (n == "b") continue; a(n); }
      foreach (var g in gs) a(g, () => { if (g == "x") return 1; return 2; });
      ls.ForEach(r => { if (r == "x") return; a(r); });
      CS
    skip.filtered.should be_true
    handler.filtered.should be_false
    lambda.filtered.should be_true
  end

  it "skips commented loops and deconstruction headers" do
    scopes("// foreach (var a in b) x();\nforeach (var (k, v) in map) x();").should be_empty
  end
end
