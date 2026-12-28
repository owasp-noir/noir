require "../../func_spec.cr"

# Starlette routers under a FastAPI parent whose prefix is a constant.
expected_endpoints = [
  Endpoint.new("/org/library/books/{item}", "GET", [Param.new("item", "", "path")]),
  Endpoint.new("/public/news", "GET"),
  Endpoint.new("/org/drafts", "GET"),
]

tester = FunctionalTester.new("fixtures/python/fastapi_starlette_constant_mount/", {
  :techs     => 2,
  :endpoints => 3,
}, expected_endpoints)
tester.perform_tests

describe "fastapi_starlette_constant_mount prefix resolution", tags: "functional" do
  it "marks only the router whose prefix is not known" do
    marks = tester.endpoints.to_h { |endpoint| {endpoint.url, endpoint.resolution} }
    marks["/org/drafts"].should eq({"prefix" => "unresolved"})
    marks["/public/news"].should be_nil
    marks["/org/library/books/{item}"].should be_nil
  end
end
