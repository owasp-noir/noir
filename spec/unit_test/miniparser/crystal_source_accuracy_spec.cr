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

describe "Crystal accuracy regressions" do
  it "indexes nested blocks in inline route tails" do
    index = Noir::CrystalSourceIndex.new(%q(get "/x" do if allowed; read(); end; done(); end))
    index.open_count.should eq 0
    index.ends[0].should eq 5
    index.body(0, true).not_nil![0].should contain("done()")
  end
end

describe "Crystal accuracy regressions" do
  it "retains outer closers after nested inline blocks" do
    index = Noir::CrystalSourceIndex.new(%q(get "/x" do items.each do |item| read(item) end end))
    index.open_count.should eq 0
    index.ends[0].should eq 4
    index.ends[1].should eq 3
  end
end

describe "Crystal accuracy regressions" do
  it "recovers later routes after an oversized unclosed expression" do
    text = "broken(\n" + "value\n" * 260 + %q(get "/after" do; show(); end)
    index = Noir::CrystalSourceIndex.new(text)
    index.lines.any?(&.starts_with?("get \"/after\"")).should be_true
  end
end

describe "Crystal accuracy regressions" do
  it "folds logical or continuations with their physical start row" do
    index = Noir::CrystalSourceIndex.new("value = first ||\n  second\nnext_call()")
    index.lines.should eq ["value = first || second", "next_call()"]
    index.rows.should eq [1, 3]
  end
end

describe "Crystal accuracy regressions" do
  it "preserves comma delimiter text inside wrapped string keys" do
    index = Noir::CrystalSourceIndex.new("params.query[\n  \"a,)\",\n]")
    index.lines.first.should eq "params.query[\"a,)\"]"
  end
end

describe Noir::CrystalSourceIndex do
  it "closes consecutive end tokens on the same physical row" do
    source = Noir::CrystalSourceIndex.new("get \"/one\" do\n if true\n  use_input\n end end\nhelper\n")
    source.open_count.should eq 0
    source.lines[source.ends[0]].should eq "end"
    source.body(0).not_nil![0].should_not contain("helper")
    source.rows.count(4).should eq 2
  end
end

describe Noir::CrystalSourceIndex do
  it "keeps a masked heredoc value unresolved as a literal path" do
    source = Noir::CrystalSourceIndex.new("PATH = <<-TEXT\n/users\nTEXT\nget PATH do; end")
    Noir::CrystalSourceIndex.literal_assignment(source.lines.first).should be_nil
  end
end
