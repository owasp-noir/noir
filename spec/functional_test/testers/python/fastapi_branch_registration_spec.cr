require "../../func_spec.cr"

paths = %w[/stable/library/titles /live/library/titles /preview/library/titles /basic/library/titles /optional/info /news /api/news]
tester = FunctionalTester.new("fixtures/python/fastapi_branch_registration/", {
  :techs     => 1,
  :endpoints => paths.size,
}, paths.map { |path| Endpoint.new(path, "GET") })
tester.perform_tests

describe "FastAPI conditional registrations", tags: "functional" do
  it "inherits uncertainty through mounts and lets an unconditional include establish the same path" do
    tester.endpoints.each do |endpoint|
      if endpoint.url.in?("/stable/library/titles", "/live/library/titles")
        endpoint.resolution.try(&.["registration"]?).should be_nil
      else
        endpoint.resolution.should eq({"registration" => "unresolved"})
      end
    end
  end
end
