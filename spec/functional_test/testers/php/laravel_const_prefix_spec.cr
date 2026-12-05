require "../../func_spec.cr"

# Group prefixes and route paths written as PHP expressions: class constants
# (imported, aliased, fully qualified, `self::` in a provider, a constant
# built from another, one inherited from a parent, an interface or a trait),
# backed enum cases, `.` concatenation, parentheses and variables assigned by
# straight-line statements (at file scope or in a group closure, captured by
# `use` or an arrow function). They apply to closure groups, fluent chains,
# resource chains and included route files alike.
served = [
  # The issue: `Route::prefix(ApiV1::PREFIX)->group(base_path(...))`.
  "/v1/ping", "/v2/inc/x/inc", "/svc/v9/status",
  "/v2/closure", "/v2/inner/deep", "/v2/arr/a", "/v2/fq/a", "/v2/al/a", "/v2/n/ref",
  "/v2/ch/chained", "/v3/enum", "/v4/paren/a", "/const-path", "/v2/mw/a",
  "/v2/var/a", "/typed/a", "/v2/res/photos", "/v2/two1/a", "/typed/two2/a",
  # A constant prefix on a route nested in a prefixed group, never also
  # reported without the group's prefix, and the last prefix call of a chain.
  "/g/v2/x", "/second/twoprefix", "/v2/lit/a",
  "/base/inherited", "/iv/iface", "/tr/trait",
  "/lit2/loc/d", "/lit2/loc/e", "/g/pp/y",
  "/one/twice-one", "/two/twice-two",
]
expected_endpoints = served.map { |url| Endpoint.new(url, "GET") }
expected_endpoints << Endpoint.new("/other-path/more", "POST")

# A prefix that does not evaluate (an unknown parent class, a runtime
# constant, a vendor class, a partial concatenation, a method call, a
# variable the closure does not capture): the route is kept with the path it
# adds and marked, since the URL it is served at is not known.
unresolved = ["/vendor-parent", "/computed", "/unknown", "/partial", "/method", "/gs/y"]

tester = FunctionalTester.new("fixtures/php/laravel_const_prefix/", {
  :techs     => 2,
  :endpoints => expected_endpoints.size + unresolved.size,
}, expected_endpoints)
tester.perform_tests

describe "Laravel prefix expressions", tags: "functional" do
  it "marks only the routes under a prefix it cannot read" do
    marked = tester.endpoints.select(&.resolution)
    marked.map(&.url).sort!.should eq(unresolved.sort)
    marked.map(&.resolution).uniq!.should eq([{"prefix" => Endpoint::RESOLUTION_UNRESOLVED}])
  end

  it "does not report a route path naming a constant it cannot read" do
    tester.endpoints.none?(&.url.includes?("missing")).should be_true
  end
end
