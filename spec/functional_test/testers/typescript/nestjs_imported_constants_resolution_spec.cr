require "../../func_spec.cr"

describe "NestJS imported route constants", tags: "functional" do
  it "marks only the prefixes no import binding resolves" do
    endpoints = FunctionalTester.new("fixtures/typescript/nestjs_imported_constants/", nil, nil).endpoints
    unresolved = endpoints.select { |endpoint| endpoint.resolution.try(&.["prefix"]?) == "unresolved" }
    unresolved.map(&.url).sort!.should eq ["/api/fn-x", "/api/lp-a", "/api/orders-list", "/api/pkg-x", "/api/trim-x"]
    endpoints.find!(&.url.==("/api/pets")).handler.try(&.name).should eq "PetsController.list"
    urls = endpoints.map(&.url)
    urls.should_not contain "/api/who"
    # A same-named const in a nested scope of the imported module is not its export.
    ["/api/internal/list", "/api/method/list", "/api/legacy-orders/orders-list", "/api/base/shadow/t", "/api/wrong/g", "/api/first/lp-a"].each do |wrong|
      urls.should_not contain wrong
    end
    endpoints.find!(&.url.==("/api/base/dflt/t")).resolution.should be_nil
  end
end
