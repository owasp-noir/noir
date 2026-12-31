require "spec"
require "../../../src/miniparsers/js_object_config_extractor"

private def static_js_config(source : String, keys = ["path"])
  Noir::JSObjectConfigExtractor.extract(source, keys, "config.ts").first
end

describe "JavaScript static configs" do
  it "recognizes canonical numeric config keys without borrowing their values" do
    config = static_js_config(%q(const c = { 0: 'zero', 12: 'twelve', path: '/items' };), ["0", "12", "path"])
    config.string("0").should eq("zero")
    config.string("12").should eq("twelve")
  end

  it "keeps empty quoted keys distinct from their values and ignores comment extras" do
    config = static_js_config(%q(const c = { '': 'empty', path: /* route */ '/items' };), ["", "path"])
    config.string("").should eq("empty")
    config.string("path").should eq("/items")
  end

  it "keeps interpolated route values unresolved instead of joining static fragments" do
    config = static_js_config(%q(const c = { path: `/prefix/${id}/tail` };))
    config.data.has_key?("path").should be_true
    config.string("path").should be_nil
    static_js_config(%q(const c = { path: `/\u0061/\${fixed}` };)).string("path").should eq("/a/${fixed}")
  end
end
