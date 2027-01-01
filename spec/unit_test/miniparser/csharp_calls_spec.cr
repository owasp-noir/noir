require "spec"
require "../../../src/miniparsers/csharp_calls"
require "../../../src/miniparsers/csharp_branches"

describe Noir::CSharpDeclParser do
  it "keeps comparisons and shifts from changing argument boundaries" do
    source = <<-CS
      Use(x<y, next);
      Use(Check(x > y, count), tail);
      Use(x<<2, y>>1, z);
      Use(x < y, z >> 1, a > b);
      Use(2 < x, y > (a + b));
      CS
    calls = Noir::CSharpDeclParser.calls(source, ["Use"])
    calls.map(&.args.map(&.text)).should eq([
      ["x<y", "next"],
      ["Check(x > y, count)", "tail"],
      ["x<<2", "y>>1", "z"],
      ["x < y", "z >> 1", "a > b"],
      ["2 < x", "y > (a + b)"],
    ])
  end

  it "keeps generic type arguments together across whitespace and comments" do
    source = "Use(Build /* type */ <A, Pair<B, C>>(x), done);"
    call = Noir::CSharpDeclParser.calls(source, ["Use"]).first
    call.args.size.should eq(2)
    call.args.first.text.should end_with("<A, Pair<B, C>>(x)")
    call.args.last.text.should eq("done")
  end

  it "distinguishes typed out arguments and patterns from paired comparisons" do
    source = "Use(out Dictionary<K, V> result, next); Use(item is Pair<A, B> pair, done); Use(a < b, c > d);"
    Noir::CSharpDeclParser.calls(source, ["Use"]).map(&.args.map(&.text)).should eq([
      ["out Dictionary<K, V> result", "next"],
      ["item is Pair<A, B> pair", "done"],
      ["a < b", "c > d"],
    ])
  end

  it "keeps generic attributes, constructor arguments and parameter types intact" do
    source = <<-CS
      [Pair<string, int>("one"), Other]
      class Example : Base {
          public Example(Dictionary <string, int> values) : base(Build<A, B>(values), 2) {}
      }
      CS
    type = Noir::CSharpDeclParser.parse(Noir::CSharpLexer.new(source)).types.first
    type.attributes.map(&.name).should eq(["Pair", "Other"])
    type.attributes.first.args.first.literal.should eq("one")
    ctor = type.constructors.first
    ctor.params.map(&.type).should eq(["Dictionary <string, int>"])
    ctor.initializer_args.not_nil!.map(&.text).should eq(["Build<A, B>(values)", "2"])
  end

  it "reads raw strings with matching quote counts and rejects expressions" do
    Noir::CSharpDecl.literal(%q(""""a"""b"""")).should eq(%q(a"""b))
    Noir::CSharpDecl.literal(%q("""/가""")).should eq("/가")
    Noir::CSharpDecl.literal(%q("""/a""" + """b""")).should be_nil
    Noir::CSharpDecl.literal(%q("""/a"")).should be_nil
  end

  it "indexes named and generic calls across lines, ignoring comments and strings" do
    source = <<-CS
      // group.MapGet("/ignored", f);
      var sample = "MapGet(...)";
      group.MapGet<Dictionary<string, int>>(
        handler: (string q = "=>,") => f(q),
        pattern: @"/café");
      CS
    call = Noir::CSharpDeclParser.calls(source, ["MapGet"]).first
    call.receiver.should eq("group")
    call.row.should eq(2)
    call.end_row.should eq(4)
    call.type_args.should eq("Dictionary<string, int>")
    call.argument("pattern").try(&.literal).should eq("/café")
    handler = call.argument("handler", 1).not_nil!.text
    Noir::CSharpDeclParser.new(Noir::CSharpLexer.new(handler)).lambda_parameters.should eq(%(string q = "=>,"))
  end

  it "distinguishes declarations, constructors and member calls" do
    calls = Noir::CSharpDeclParser.calls(%([Option("name")] void Map() { new Option("flag"); app.Map("/", h); }), %w[Option Map])
    calls.select(&.constructor).map(&.literal).should eq ["flag"]
    calls.select(&.member_access).map(&.literal).should eq ["/"]
  end

  it "separates successive invocations and nested generic arguments" do
    calls = Noir::CSharpDeclParser.calls(%(Use(Build<A, B>(x), "a,b"); Use(other);), ["Use"])
    calls.map(&.args.size).should eq([2, 1])
    calls.first.literal(1).should eq("a,b")
  end
end

describe Noir::CSharpBranches do
  it "joins guard lines and respects nested switch labels regardless of indentation" do
    branches = Noir::CSharpBranches.new(Noir::CSharpLexer.new(<<-CS))
      switch (method) {
      case "GET":
        if (path ==
            "/one") {
          Send("}");
        }
            case "POST":
        Save();
      }
      CS
    branches.code[2].should contain("/one")
    branches.block(1).should contain("Send")
    branches.block(1).should_not contain("Save")
  end
end
