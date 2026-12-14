require "../../spec_helper"
require "../../../src/analyzer/analyzers/elixir/elixir_plug"

private def plug_path_params(line : String) : Hash(String, Array(String))
  analyzer = Analyzer::Elixir::Plug.new(create_test_options)
  analyzer.line_to_endpoint(line).to_h do |endpoint|
    {"#{endpoint.method} #{endpoint.url}", endpoint.params.select(&.param_type.==("path")).map(&.name)}
  end
end

describe "Analyzer::Elixir::Plug path params in a prefixed segment" do
  it "adds every path param, in route order, when one follows a literal prefix" do
    plug_path_params(%(get "/api/v:version/pages/:id" do)).should eq({"GET /api/v:version/pages/:id" => ["version", "id"]})
  end

  it "leaves whole-segment params and forward mounts to the shared pass" do
    plug_path_params(%(get "/pages/:id" do)).should eq({"GET /pages/:id" => [] of String})
    plug_path_params(%(forward "/t:ver", to: Child)).should eq({"ANY /t:ver" => [] of String})
  end
end
