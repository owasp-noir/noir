require "spec"
require "../../../src/miniparsers/crystal_request_extractor"

describe "Crystal accuracy regressions" do
  it "extracts every request key on a statement" do
    reads = Noir::CrystalRequestExtractor.extract(%q(params.query["a"] + params.query["b"]), {"params.query" => "query"})
    reads.map(&.name).should eq ["a", "b"]
    reads.map(&.kind).should eq ["query", "query"]
  end
end

describe "Crystal accuracy regressions" do
  it "supports legacy single quoted request keys" do
    reads = Noir::CrystalRequestExtractor.extract(%q(params.query['q']), {"params.query" => "query"})
    reads.map(&.name).should eq ["q"]
  end
end
