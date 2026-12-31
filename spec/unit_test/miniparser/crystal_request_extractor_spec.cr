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

describe "Crystal accuracy regressions" do
  it "accepts whitespace around request subscripts" do
    reads = Noir::CrystalRequestExtractor.extract("params.query [\n \"page\" \n]", {"params.query" => "query"})
    reads.map(&.name).should eq ["page"]
  end
end

describe "Crystal accuracy regressions" do
  it "skips documentation and percent strings before a real read" do
    reads = Noir::CrystalRequestExtractor.extract(%q(note = %q{params.query["fake"]}; params.query["real"]), {"params.query" => "query"})
    reads.map(&.name).should eq ["real"]
  end
end

describe "Crystal accuracy regressions" do
  it "accepts fetch with default values" do
    reads = Noir::CrystalRequestExtractor.extract(%q(params.query.fetch("page", "1")), {"params.query" => "query"})
    reads.map(&.name).should eq ["page"]
  end
end

describe "Crystal accuracy regressions" do
  it "extracts fetch_all query keys" do
    reads = Noir::CrystalRequestExtractor.extract(%q(params.query.fetch_all("tag")), {"params.query" => "query"})
    reads.map(&.name).should eq ["tag"]
  end
end

describe "Crystal accuracy regressions" do
  it "extracts getter cookie keys" do
    reads = Noir::CrystalRequestExtractor.extract(%q(cookies.get("session")), {"cookies" => "cookie"})
    reads.map(&.name).should eq ["session"]
  end
end

describe "Crystal accuracy regressions" do
  it "extracts raw cookie getter keys" do
    reads = Noir::CrystalRequestExtractor.extract(%q(cookies.get_raw("session")), {"cookies" => "cookie"})
    reads.map(&.name).should eq ["session"]
  end
end

describe "Crystal accuracy regressions" do
  it "extracts symbol keys without colon prefixes" do
    reads = Noir::CrystalRequestExtractor.extract(%q(params.get(:user_id)), {"params" => "query"})
    reads.map(&.name).should eq ["user_id"]
  end
end

describe "Crystal accuracy regressions" do
  it "does not emit interpolated keys as literal parameters" do
    reads = Noir::CrystalRequestExtractor.extract(%q(params.query["#{dynamic}"] + params.query["fixed"]), {"params.query" => "query"})
    reads.map(&.name).should eq ["fixed"]
  end
end

describe "Crystal accuracy regressions" do
  it "rejects instance variables and unrelated receiver chains" do
    reads = Noir::CrystalRequestExtractor.extract(%q(@params.query["fake"] + other.params.query["other"] + params.query["real"]), {"params.query" => "query"})
    reads.map(&.name).should eq ["real"]
  end
end

describe "Crystal accuracy regressions" do
  it "captures escaped quotes without truncating the key" do
    reads = Noir::CrystalRequestExtractor.extract(%q(params.query["a\"b"]), {"params.query" => "query"})
    reads.map(&.name).should eq [%q(a"b)]
  end
end

describe "Crystal accuracy regressions" do
  it "retains apostrophes and decodes escaped backslashes" do
    reads = Noir::CrystalRequestExtractor.extract(%q(params.query["owner's"] + params.query["a\\b"]), {"params.query" => "query"})
    reads.map(&.name).should eq ["owner's", %q(a\b)]
  end
end

describe "Crystal accuracy regressions" do
  it "extracts literal keys from presence checks" do
    reads = Noir::CrystalRequestExtractor.extract(%q(params.query.has_key?("preview")), {"params.query" => "query"})
    reads.map(&.name).should eq ["preview"]
  end
end

describe "Crystal accuracy regressions" do
  it "skips key-free expressions and rejects dynamic subscripts" do
    Noir::CrystalRequestExtractor.extract("params.query[name]", {"params.query" => "query"}).should be_empty
    Noir::CrystalRequestExtractor.extract(%q(params.query["prefix" + name]), {"params.query" => "query"}).should be_empty
  end
end

describe "Crystal accuracy regressions" do
  it "handles dense request reads without rescanning each prefix" do
    source = (1..200).map { |i| %(params.query["q#{i}"]) }.join(" + ")
    reads = Noir::CrystalRequestExtractor.extract(source, {"params.query" => "query"})
    reads.size.should eq 200
    reads.last.name.should eq "q200"
  end
end

describe Noir::CrystalRequestExtractor do
  it "streams each input in source order without requiring an Access array" do
    source = %q(note = %q{params["fake"]}; params["first"]; headers["X-Key"]; params[:last])
    inputs = [] of Tuple(String, String)
    Noir::CrystalRequestExtractor.each_access(source, {"params" => "query", "headers" => "header"}) do |name, kind|
      inputs << {name, kind}
    end
    inputs.should eq [{"first", "query"}, {"X-Key", "header"}, {"last", "query"}]
  end
end
