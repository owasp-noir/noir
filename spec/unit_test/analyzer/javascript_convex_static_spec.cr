require "../../spec_helper"
require "../../../src/analyzer/analyzers/javascript/convex"

describe "Convex static route values" do
  it "keeps only complete final method and path declarations" do
    locator = CodeLocator.instance
    locator.clear_all
    path = "/virtual-convex/http.ts"
    source = <<-'TS'
      import { httpRouter } from 'convex/server';
      const http = httpRouter();
      http.route({ method: 'GET', path: `/\u0061pi`, handler });
      http.route({ method: 'GET', path: `/dynamic/${id}`, handler });
      http.route({ method: 'GET', path: '/overridden', handler, ...runtime });
      http.route({ ...runtime, method: 'POST', path: '/final', handler });
      TS
    locator.register_file(path, source)
    options = create_test_options
    options["base"] = YAML::Any.new([YAML::Any.new("/virtual-convex")])
    Analyzer::Javascript::Convex.new(options).analyze.map { |endpoint| {endpoint.method, endpoint.url} }
      .should eq([{"GET", "/api"}, {"POST", "/final"}])
  ensure
    CodeLocator.instance.clear_all
  end
end
