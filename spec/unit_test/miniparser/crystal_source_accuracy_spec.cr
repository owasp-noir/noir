require "spec"
require "../../../src/miniparsers/crystal_source_index"

describe "Crystal accuracy regressions" do
  it "finds a route after many quoted route examples" do
    source = (1..100).map { |i| %(note#{i} = %q{get "/fake#{i}"}) }.join("; ") + %q(; get "/real")
    Noir::CrystalSourceIndex.literal_call(source, ["get"]).should eq({"get", "/real"})
  end
end
