require "file_utils"
require "../../../../spec_helper"
require "../../../../../src/models/code_locator"
require "../../../../../src/utils/http_symbols"
require "../../../../../src/analyzer/analyzers/javascript/express"

describe "Express route helper matching on a large file" do
  it "matches many helper chains without duplicating their parser routes" do
    n = 500
    content = String.build do |io|
      io << "const express = require('express');\n"
      io << "const app = express();\n"
      io << "const handlers = { handle(req, res) { res.send('ok'); } };\n"
      io << "function registerRoutes(router, "
      io << n.times.map { |i| "p#{i}" }.join(", ")
      io << ", ctl) {\n"
      n.times { |i| io << "  router.route(p#{i}).get(ctl.handle);\n" }
      io << "}\nregisterRoutes(app, "
      io << n.times.map { |i| "'/api/r#{i}'" }.join(", ")
      io << ", handlers);\nmodule.exports = app;\n"
    end
    temp_dir = File.tempname("noir_express_route_helper_scaling")
    begin
      Dir.mkdir_p(temp_dir)
      app = File.join(temp_dir, "app.js")
      File.write(app, content)
      locator = CodeLocator.instance
      locator.clear_all
      locator.register_file(app, content)
      options = create_test_options
      options["base"] = YAML::Any.new([YAML::Any.new(temp_dir)])

      endpoints = Analyzer::Javascript::Express.new(options).analyze
      endpoints.size.should eq(n)
      endpoints.any? { |endpoint| endpoint.method == "GET" && endpoint.url == "/api/r0" }.should be_true
      endpoints.any? { |endpoint| endpoint.method == "GET" && endpoint.url == "/api/r#{n - 1}" }.should be_true
    ensure
      CodeLocator.instance.clear_all
      FileUtils.rm_rf(temp_dir)
    end
  end
end
