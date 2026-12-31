require "./crystal_engine_spec"

describe "Crystal accuracy regressions" do
  it "maps shared request reads into endpoint parameter types" do
    harness = CrystalEngineSpecHarness.new(create_test_options)
    params = harness.test_request_params(%q(request.headers["X-Key"] + request.cookies["sid"]), {"request.headers" => "header", "request.cookies" => "cookie"})
    params.map { |p| {p.name, p.param_type} }.should eq [{"X-Key", "header"}, {"sid", "cookie"}]
  end
end

require "../../../src/analyzer/analyzers/crystal/kemal"

describe "Crystal accuracy regressions" do
  it "returns every Kemal read for its actual context receiver" do
    analyzer = Analyzer::Crystal::Kemal.new(create_test_options)
    params = analyzer.line_to_params(%q(ctx.params.query["page"] + ctx.params.body.fetch("name", "") + env.params.query["wrong"]), "ctx")
    params.map { |p| {p.name, p.param_type} }.should eq [{"page", "query"}, {"name", "form"}]
  end
end
