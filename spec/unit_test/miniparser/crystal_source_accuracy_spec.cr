require "spec"
require "../../../src/miniparsers/crystal_source_index"

describe "Crystal accuracy regressions" do
  it "finds a route after many quoted route examples" do
    source = (1..100).map { |i| %(note#{i} = %q{get "/fake#{i}"}) }.join("; ") + %q(; get "/real")
    Noir::CrystalSourceIndex.literal_call(source, ["get"]).should eq({"get", "/real"})
  end
end

describe "Crystal accuracy regressions" do
  it "decodes escaped quote punctuation in route paths" do
    Noir::CrystalSourceIndex.literal_call(%q(get "/owner\"s"), ["get"]).should eq({"get", %q(/owner"s)})
  end
end

describe "Crystal accuracy regressions" do
  it "rejects unresolved concatenated route arguments" do
    Noir::CrystalSourceIndex.literal_call(%q(get "/prefix" + suffix do), ["get"]).should be_nil
    Noir::CrystalSourceIndex.literal_call(%q(get "/prefix".downcase do), ["get"]).should be_nil
    Noir::CrystalSourceIndex.literal_call(%q(get("/fixed") do), ["get"]).should eq({"get", "/fixed"})
  end
end
