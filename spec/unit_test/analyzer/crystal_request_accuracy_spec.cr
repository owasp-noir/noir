require "./crystal_engine_spec"

describe "Crystal accuracy regressions" do
  it "maps shared request reads into endpoint parameter types" do
    harness = CrystalEngineSpecHarness.new(create_test_options)
    params = harness.test_request_params(%q(request.headers["X-Key"] + request.cookies["sid"]), {"request.headers" => "header", "request.cookies" => "cookie"})
    params.map { |p| {p.name, p.param_type} }.should eq [{"X-Key", "header"}, {"sid", "cookie"}]
  end
end
