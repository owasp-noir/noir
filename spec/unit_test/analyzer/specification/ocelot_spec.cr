require "../../../spec_helper"
require "../../../../src/models/code_locator"
require "../../../../src/analyzer/analyzers/specification/ocelot"

describe "Ocelot Analyzer" do
  it "emits each normalized upstream method once" do
    path = File.tempname("ocelot-methods", ".json")
    File.write(path, <<-JSON)
      {"Routes": [{"UpstreamPathTemplate": "/items",
        "UpstreamHttpMethod": ["Get", "GET", "post", "POST"]}]}
      JSON
    locator = CodeLocator.instance
    locator.clear_all
    locator.push Noir::LocatorKeys::OCELOT_SPEC, path

    endpoints = Analyzer::Specification::Ocelot.new(create_test_options).analyze
    endpoints.map { |e| {e.url, e.method} }.should eq([
      {"/items", "GET"},
      {"/items", "POST"},
    ])
  ensure
    CodeLocator.instance.clear_all
    File.delete(path) if path && File.exists?(path)
  end
end
