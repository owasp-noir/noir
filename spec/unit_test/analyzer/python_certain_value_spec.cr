require "../../spec_helper"
require "../../../src/models/noir"
require "../../../src/analyzer/analyzers/python/tornado"
require "file_utils"

class TornadoCertainValueHarness < Analyzer::Python::Tornado
  def value(text : String, file : String) : String?
    certain_value(Noir::TornadoRoutes.expression(text) || return, file, nil, 100)
  end
end

describe "Analyzer::Python::Tornado#certain_value" do
  it "gives a value only when every name has one binding" do
    root = File.tempname("noir-certain-values")
    file = File.join(root, "app.py")
    Dir.mkdir_p(root)
    File.write(file, <<-PY)
      BASE = "/base"
      DERIVED = BASE + "/derived"
      TWICE = "/old"
      TWICE = "/new"
      UNREAD = read()
      PY
    options = create_test_options
    options["base"] = YAML::Any.new([YAML::Any.new(root)])
    locator = CodeLocator.instance
    previous_bases = locator.scan_base_paths
    begin
      locator.clear_all
      locator.scan_base_paths = [root]
      locator.register_path(file)
      tornado = TornadoCertainValueHarness.new(options)
      {
        %q("/a")               => "/a",
        %q(DERIVED + "/x")     => "/base/derived/x",
        %q(f"{BASE}/{{id}}")   => "/base/{id}",
        %q("%s/x" % BASE)      => "/base/x",
        %q(TWICE)              => nil,
        %q(BASE + UNREAD)      => nil,
        %q(f"{BASE}/{UNREAD}") => nil,
        %q("/%s" % UNREAD)     => nil,
      }.each { |text, expected| tornado.value(text, file).should eq(expected) }
    ensure
      locator.clear_all
      locator.scan_base_paths = previous_bases
      FileUtils.rm_rf(root)
    end
  end
end
