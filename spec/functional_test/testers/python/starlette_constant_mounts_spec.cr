require "../../func_spec.cr"

# A path given as a name or an expression is the same path as its literal:
# local, imported, aliased, re-exported and derived constants, `+`, f-strings,
# and the name the enclosing function reads rather than a same-named decoy. A
# list, router or factory result is served only where it is really placed.
expected = %w[
  /api/v1/reports /api/v1/listed /api/v1/grown /api/v1/leaf/appended
  /local/l /local/kw/k /local/method/m /local/static/* /plain/p
  /base/attribute /base/cat/c /base/derived/d /base/sub /package/reexported
  /outer/literal/x /outer/inner/y /wrapped/inner/built /slash/s /empty
  /first/shared /second/shared /first/one /first/leaf-one /second/two /second/leaf/returned
  /fn-a/a /fn-b/b /fn-each/each /bound-below/late /leaf /leaf/added
].map { |url| Endpoint.new(url, "GET") }
expected << Endpoint.new("/base/fstring/{key}/f", "GET", [Param.new("key", "", "path")])
expected << Endpoint.new("/orgs/{org_id}/members", "GET", [Param.new("org_id", "", "path")])
{"/leaf/ws", "/leaf/socket"}.each { |url| expected << Endpoint.new(url, "GET").tap(&.protocol=("ws")) }

tester = FunctionalTester.new("fixtures/python/starlette_constant_mounts/", {
  :techs     => 1,
  :endpoints => expected.size,
}, expected)
tester.perform_tests

describe "starlette_constant_mounts prefix resolution", tags: "functional" do
  it "marks no route, since every path is certain" do
    tester.endpoints.reject(&.resolution.nil?).map(&.url).should be_empty
  end
end
