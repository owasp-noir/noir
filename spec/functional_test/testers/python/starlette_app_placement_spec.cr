require "../../func_spec.cr"

# An app with a constant mount is a root only if nothing else holds it. Each
# form that places it gives the full path or a `prefix: unresolved` mark.
certain = %w[
  /v/known/call-router /v/known/call-routes /v/known/walrus /v/known/renamed
  /root/known/tested /known/own /top
  /known/reopened /again/reopened /again/opened /v/known/mixed /v/mixed-literal
]
unread = %w[
  /v/known/instance /v/known/sliced /v/known/indexed /root/known/method
  /known/default /known/helped /known/listed
  /known/wrapped /left/known/left /right/known/right
]

tester = FunctionalTester.new("fixtures/python/starlette_app_placement/", {
  :techs     => 1,
  :endpoints => certain.size + unread.size,
}, (certain + unread).map { |url| Endpoint.new(url, "GET") })
tester.perform_tests

describe "starlette_app_placement prefix resolution", tags: "functional" do
  it "marks only the apps that are not followed to their mount" do
    marks = tester.endpoints.to_h { |endpoint| {endpoint.url, endpoint.resolution} }
    certain.each { |url| marks[url].should be_nil }
    unread.each { |url| marks[url].should eq({"prefix" => "unresolved"}) }
  end
end
