require "spec"
require "../../../src/miniparsers/python_request_fields"

private alias ExpressionKeys = Noir::PythonRequestKeys

private def expression_key(text : String, values = {} of String => String)
  ExpressionKeys.resolve(text, ExpressionKeys::Lookup.new { |name| values[name]? })
end

describe "Python key expression cache" do
  it "bounds values supplied by a lookup" do
    expression_key("NAME", {"NAME" => "x" * (ExpressionKeys::MAX_SIZE + 1)}).should be_nil
  end

  it "does not interpret an integer as a symbol" do
    expression_key("123", {"123" => "invented"}).should be_nil
  end

  it "normalizes whitespace between attribute components" do
    expression_key("config . KEY", {"config.KEY" => "page"}).should eq("page")
  end

  it "retains Unicode symbol names" do
    expression_key("이름", {"이름" => "검색"}).should eq("검색")
  end

  it "retains Unicode attribute names" do
    expression_key("설정.이름", {"설정.이름" => "검색"}).should eq("검색")
  end

  it "resolves a reused expression against updated values" do
    values = {"NAME" => "first"}
    expression_key("NAME + '_key'", values).should eq("first_key")
    values["NAME"] = "second"
    expression_key("NAME + '_key'", values).should eq("second_key")
  end

  it "keeps lookups from different scopes separate" do
    expression_key("NAME + '_key'", {"NAME" => "outer"}).should eq("outer_key")
    expression_key("NAME + '_key'", {"NAME" => "inner"}).should eq("inner_key")
  end

  it "does not remember an unresolved binding as a result" do
    expression_key("LATER + '_key'").should be_nil
    expression_key("LATER + '_key'", {"LATER" => "new"}).should eq("new_key")
  end

  it "does not remember a missing helper as a result" do
    lookup = ExpressionKeys::Lookup.new { |_| nil }
    ExpressionKeys.resolve("named('page')", lookup).should be_nil
    fn = ExpressionKeys.helper("def named(part): return part", {} of String => String)
    functions = ExpressionKeys::Functions.new { |_| fn }
    ExpressionKeys.resolve("named('page')", lookup, functions).should eq("page")
  end

  it "reads a helper's current globals" do
    globals = {"NAME" => "first"}
    fn = ExpressionKeys.helper("def named(): return NAME + '_key'", globals)
    functions = ExpressionKeys::Functions.new { |_| fn }
    lookup = ExpressionKeys::Lookup.new { |_| nil }
    ExpressionKeys.resolve("named()", lookup, functions).should eq("first_key")
    globals["NAME"] = "second"
    ExpressionKeys.resolve("named()", lookup, functions).should eq("second_key")
  end

  it "rejects malformed expressions before calling a lookup" do
    looked_up = false
    lookup = ExpressionKeys::Lookup.new { |_| looked_up = true; "wrong" }
    2.times { ExpressionKeys.resolve("NAME + (", lookup).should be_nil }
    looked_up.should be_false
  end

  it "preserves results across the shared scan reset" do
    expression_key("NAME + '_key'", {"NAME" => "before"}).should eq("before_key")
    Noir::ExtractionResultCache.clear_all
    expression_key("NAME + '_key'", {"NAME" => "after"}).should eq("after_key")
  end
end
