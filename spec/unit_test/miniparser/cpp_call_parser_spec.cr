require "../../spec_helper"
require "../../../src/miniparsers/cpp_call_parser"

describe Noir::CppCallParser do
  it "separates nested arguments without splitting raw strings or character literals" do
    source = %q(call("한", f(1, 2), ',', R"x(hi", )x", {1, 2}))
    call = Noir::CppCallParser.parse(source, 4).not_nil!
    call.finish.should eq source.bytesize - 1
    call.arguments.should eq [%q("한"), "f(1, 2)", "','", %q(R"x(hi", )x"), "{1, 2}"]
  end

  it "keeps statement rows when calls span lines or share a line" do
    source = "one( // )\n  \"x;y\"); two();\nthree();"
    statements = Noir::CppCallParser.statements(source)
    statements.map(&.row).should eq [1, 2, 3]
    statements[1].text.should eq "two();"
    Noir::CppCallParser.parse("one(broken", 3).should be_nil
  end

  it "skips a literal match before a real call in the same statement" do
    source = %q(use(R"doc(app.add_flag("--ghost"))doc", app.add_flag("--live"));)
    statement = Noir::CppCallParser.statements(source).first
    statement.code_match(/add_flag\("([^"]+)"/).try(&.[1]).should eq "--live"
  end
end
