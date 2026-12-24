require "../../spec_helper"
require "../../../src/models/noir"
require "file_utils"

private def scan_tree(root : String) : Array(Endpoint)
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(root)])
  runner = NoirRunner.new(options)
  runner.detect
  runner.analyze
  runner.endpoints
ensure
  CodeLocator.instance.reset_files
end

# One unrelated source file with a multi-megabyte single line can blow PCRE2's
# match limit in a whole-file regex. That used to raise out of the analyzer
# and the tech-level rescue dropped every endpoint the tech had found.
describe "oversized single-line source isolation" do
  before_each { Noir::SkippedFiles.clear }
  after_each { Noir::SkippedFiles.clear }

  it "skips only the oversized file for python_flask" do
    root = File.tempname("noir-python_flask-big-line")
    begin
      Dir.mkdir_p(root)
      File.write(File.join(root, "app.py"), %(from flask import Flask\napp = Flask(__name__)\n\n@app.route("/ok")\ndef ok():\n    return "ok"\n))
      File.write(File.join(root, "data.py"), "B = \"%s\"\n" % ("x" * 6_000_000))

      scan_tree(root).map(&.url).should contain("/ok")
      failure = Noir::SkippedFiles.failures.find! { |f| f.tech == "python_flask" }
      failure.message.should contain("data.py")
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "keeps routes after a large literal and in sibling files for lua_lor" do
    root = File.tempname("noir-lua_lor-big-line")
    begin
      Dir.mkdir_p(root)
      app = %(local lor = require("lor.index")\nlocal app = lor()\napp:get("/ok", function(req, res, next) res:send("ok") end)\napp:run()\n)
      File.write(File.join(root, "app.lua"), app)
      # The call index masks literal bodies before looking for use() calls.
      # This input used to exhaust the whole-file mount regex's match limit.
      literal = "local B = \"use %s\"\n" % ("x" * 6_000_000)
      File.write(File.join(root, "data.lua"), literal + app.sub("/ok", "/after"))

      urls = scan_tree(root).map(&.url)
      urls.should contain("/ok")
      urls.should contain("/after")
      Noir::SkippedFiles.failures.any? { |f| f.tech == "lua_lor" }.should be_false
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
