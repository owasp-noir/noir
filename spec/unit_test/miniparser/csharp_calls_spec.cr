require "spec"
require "../../../src/miniparsers/csharp_calls"
require "../../../src/miniparsers/csharp_branches"

describe Noir::CSharpDeclParser do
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
