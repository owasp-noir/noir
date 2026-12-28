require "../../func_spec.cr"

# Litestar's `asgi(path=CONST, is_mount=True)` around a Starlette app. Without
# a path the app is served at the root.
tester = FunctionalTester.new("fixtures/python/starlette_asgi_constant_mount/", {
  :techs     => 2,
  :endpoints => 3,
}, [
  Endpoint.new("/sites/{site}/hello", "GET", [Param.new("site", "", "path")]),
  Endpoint.new("/unread", "GET"),
  Endpoint.new("/default", "GET"),
])
tester.perform_tests

describe "starlette_asgi_constant_mount prefix resolution", tags: "functional" do
  it "marks only the app whose path is not known" do
    marks = tester.endpoints.to_h { |endpoint| {endpoint.url, endpoint.resolution} }
    marks["/unread"].should eq({"prefix" => "unresolved"})
    marks["/default"].should be_nil
    marks["/sites/{site}/hello"].should be_nil
  end
end
