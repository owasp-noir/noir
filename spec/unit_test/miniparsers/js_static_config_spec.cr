require "spec"
require "../../../src/miniparsers/js_object_config_extractor"

private def static_js_config(source : String, keys = ["path"])
  Noir::JSObjectConfigExtractor.extract(source, keys, "config.ts").first
end

describe "JavaScript static configs" do
  it "checks every required key before accepting small candidates and still finds nested routes" do
    source = "const c = { path: '/ignore', nested: { method: 'GET', path: '/kept' } };"
    Noir::JSObjectConfigExtractor.extract(source, ["method", "path"]).map(&.string("path")).should eq(["/kept"])
  end

  it "distinguishes final routing strings from values preceding unknown overrides" do
    config = static_js_config("const c = { path: '/old', ...runtime, method: 'GET' };")
    config.string("path").should eq("/old")
    config.resolved_string("path").should be_nil
    config.resolved_string("method").should eq("GET")
    config = static_js_config("const c = { ...runtime, path: '/final' };")
    config.resolved_string("path").should eq("/final")
  end

  it "keeps duplicate requirements and repeated property definitions exact" do
    source = "const c = { path: '/old', path: '/items', method: 'GET' };"
    config = static_js_config(source, ["path", "path", "method"])
    config.string("path").should eq("/items")
    Noir::JSObjectConfigExtractor.extract("const c = { path: '/only', path: '/also' };", ["path", "method"]).should be_empty
  end

  it "finds nested route configs inside large unrelated object values" do
    noise = (0...200).map { |i| "k#{i}: { deep: { value: [1, 2, 3] } }" }.join(',')
    source = "const c = { #{noise}, nested: { path: '/kept' } };"
    Noir::JSObjectConfigExtractor.extract(source, ["path"]).map(&.string("path")).should eq(["/kept"])
  end

  it "tracks computed methods as overrides instead of unrelated textual keys" do
    config = static_js_config(%q(const c = { path: '/items', auth: false, [dynamic]() {} };))
    config.possibly_enabled?("auth").should be_true
    config = static_js_config(%q(const c = { path: '/items', auth: false, ['auth']() {} };))
    config.bool("auth").should be_nil
    config.data.has_key?("[dynamic]").should be_false
  end

  it "resolves static computed config keys while retaining unknown overrides" do
    config = static_js_config(%q(const c = { [('pa\u0074h' as const)]: '/items', auth: false, [dynamic]: value };))
    config.string("path").should eq("/items")
    config.possibly_enabled?("auth").should be_true
    static_js_config(%q(const c = { auth: false, [`auth`]: true, path: '/items' };)).bool("auth").should be_true
  end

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
