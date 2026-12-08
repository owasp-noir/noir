require "spec"
require "../../../src/miniparsers/csharp_local_values"

describe Noir::CSharpLocalValues do
  it "reads the body of an inline string collection" do
    Noir::CSharpLocalValues.collection_body(%(new[] { "a", "b" })).should eq(%( "a", "b" ))
    Noir::CSharpLocalValues.collection_body(%(new List<string> { "a" })).should eq(%( "a" ))
    Noir::CSharpLocalValues.collection_body(%(["a", "b"])).should eq(%("a", "b"))
    Noir::CSharpLocalValues.collection_body(%(names.Where(x => x != "a"))).should be_nil
    Noir::CSharpLocalValues.collection_body(%(new[] { "a" }.Skip(1))).should be_nil
  end

  it "finds the last declaration and a unique static field" do
    text = %(var xs = new[] { "a" };\n{ string[] xs = new[] { "b" }; }\nys = 1;)
    Noir::CSharpLocalValues.last_declaration(text, "xs").try(&.[1]).should eq(%(new[] { "b" }))
    Noir::CSharpLocalValues.last_declaration(text, "ys").should be_nil
    field = %(public static readonly string[] All = { "m1" };)
    Noir::CSharpLocalValues.static_field(field, "All").try(&.[1]).should eq(%({ "m1" }))
    Noir::CSharpLocalValues.static_field(field + "\n" + field, "All").should be_nil
  end

  it "finds the last group declaration and its parent" do
    text = %(var ga = app.MapGroup("/a");\nvar gb = ga.MapGroup("/b");\nvar ga = app.MapGroup("/c");)
    decl = Noir::CSharpLocalValues.group_declaration(text, "ga").not_nil!
    decl[1].should eq(%(app.MapGroup("/c")))
    Noir::CSharpLocalValues.group_parent(Noir::CSharpLocalValues.group_declaration(text, "gb").not_nil![1]).should eq("ga")
  end

  it "treats any use but a loop collection as a change" do
    Noir::CSharpLocalValues.changed?("\nforeach (var x in xs) a(x);\n", "xs").should be_false
    Noir::CSharpLocalValues.changed?("\nxs.ForEach(x => a(x));\n", "xs").should be_false
    Noir::CSharpLocalValues.changed?("\nvar alias = xs;\nalias.Clear();\n", "xs").should be_true
    Noir::CSharpLocalValues.changed?("\nxs.Add(\"c\");\n", "xs").should be_true
    Noir::CSharpLocalValues.changed?("\n}\nvar y = 1;\n", "xs").should be_true
    Noir::CSharpLocalValues.changed?("}\nSeg.All.Remove(\"t\");", "All", "Seg", scoped: false).should be_true
    Noir::CSharpLocalValues.changed?("ok = ys.All(y => y);\nforeach (var t in Seg.All) a(t);", "All", "Seg", scoped: false).should be_false
  end
end
