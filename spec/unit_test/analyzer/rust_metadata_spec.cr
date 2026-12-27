require "../../spec_helper"
require "../../../src/utils/http_symbols"
require "../../../src/analyzer/analyzers/rust/axum"

describe "Rust metadata adapter integration", tags: "functional" do
  it "resolves raw module paths and constants before extracting query and JSON fields" do
    base = File.expand_path("./spec/functional_test/fixtures/rust/axum_metadata")
    CodeLocator.instance.clear_all
    Dir.glob(File.join(base, "**", "*")).sort!.each do |path|
      next unless File.file?(path)
      CodeLocator.instance.register_file(path, File.read(path))
    end
    options = create_test_options
    options["base"] = YAML::Any.new([YAML::Any.new(base)])
    endpoints = Analyzer::Rust::Axum.new(options).analyze
    endpoints.map { |endpoint| {endpoint.method, endpoint.url} }.sort!.should eq([
      {"GET", "/api/search"}, {"POST", "/api/submit"},
    ])
    search = endpoints.find! { |endpoint| endpoint.url == "/api/search" }
    search.params.map { |param| {param.name, param.param_type} }.sort!.should eq([
      {"escaped-name", "query"}, {"firstName", "query"}, {"inboundOnly", "query"},
      {"offset", "query"}, {"wire-name", "query"},
    ])
    submit = endpoints.find! { |endpoint| endpoint.url == "/api/submit" }
    submit.params.map { |param| {param.name, param.param_type} }.should eq([{"input", "json"}])
  ensure
    CodeLocator.instance.clear_all
  end
end
