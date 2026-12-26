require "../../func_spec.cr"

routes = %w[/api/items /api/v1/items /old/items /default/items /public/items]
tester = FunctionalTester.new("fixtures/python/fastapi_router_rebinding/", {
  :techs     => 1,
  :endpoints => routes.size,
}, routes.map { |path| Endpoint.new(path, "GET") })
tester.perform_tests

describe "FastAPI router rebinding", tags: "functional" do
  it "marks conditional branches and environment defaults independently of captured aliases" do
    tester.endpoints.each do |endpoint|
      case endpoint.url
      when "/old/items"
        endpoint.resolution.should be_nil
      when "/default/items", "/public/items"
        endpoint.resolution.should eq({"prefix" => "heuristic"})
      else
        endpoint.resolution.should eq({"registration" => "unresolved"})
      end
    end
  end
end
