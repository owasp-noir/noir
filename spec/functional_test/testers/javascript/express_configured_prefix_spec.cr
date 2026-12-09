require "../../func_spec.cr"

expected_endpoints = [Endpoint.new("/health", "GET")]
tester = FunctionalTester.new("fixtures/javascript/express_configured_prefix/", {
  :techs     => 1,
  :endpoints => expected_endpoints.size,
}, expected_endpoints)
tester.perform_tests

describe "Express imported configured prefix resolution", tags: "functional" do
  it "keeps the route tail and marks its imported deployment prefix unresolved" do
    tester.endpoints.first.resolution.should eq({"prefix" => "unresolved"})
  end
end
