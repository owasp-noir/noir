require "../../func_spec.cr"

# chi reads a name used as a `Route`/`Mount` prefix or a route path at the
# declaration in scope at the call (#4134). `base := cfg.Load().BasePath +
# "/v1"` keeps its literal tail behind the unread runtime base, a
# same-named `base := "/lita"` in another function does not stand in for
# it, a local in a `case`/`default` clause shadows the package constant of
# the same name, and a parameter or a name assigned in a branch stays
# unread. The endpoint count fails if a route is also reported at a
# borrowed prefix (`/lita/status`, `/lita/two`, `/pkgp/c`, `/pkgp/s`) or a
# mounted route bare (`/m`).
expected_endpoints = [
  Endpoint.new("/v1/status", "GET"),
  Endpoint.new("/mnt/m", "GET"),
  Endpoint.new("/lita/one", "GET"),
  Endpoint.new("/b/two", "GET"),
  Endpoint.new("/param", "GET"),
  Endpoint.new("/cond", "GET"),
  Endpoint.new("/case/c", "GET"),
  Endpoint.new("/case2/c2", "GET"),
  Endpoint.new("/typ/t", "GET"),
  Endpoint.new("/sel/s", "GET"),
  Endpoint.new("/pkgp/pk", "GET"),
  Endpoint.new("/s1/s2/straight", "GET"),
  Endpoint.new("/inline/ping", "GET"),
  Endpoint.new("/nest/deep/leaf", "GET"),
  Endpoint.new("/pkg/item", "GET"),
  Endpoint.new("/seg/x", "GET"),
  Endpoint.new("/pathvar", "GET"),
  Endpoint.new("/only", "GET"),
  Endpoint.new("/api/v2/extra/e", "GET"),
  Endpoint.new("/loop", "GET"),
]

tester = FunctionalTester.new("fixtures/go/chi_lexical_prefix/", {
  :techs     => 1,
  :endpoints => expected_endpoints.size,
}, expected_endpoints)
tester.perform_tests

describe "chi lexical route prefixes", tags: "functional" do
  it "marks a prefix read behind a runtime base or from a parameter as unresolved" do
    unresolved = tester.endpoints.select(&.resolution)
    unresolved.map { |ep| "#{ep.method} #{ep.url}" }.sort!.should eq([
      "GET /b/two",
      "GET /cond",
      "GET /inline/ping",
      "GET /loop",
      "GET /mnt/m",
      "GET /nest/deep/leaf",
      "GET /only",
      "GET /param",
      "GET /pathvar",
      "GET /pkg/item",
      "GET /seg/x",
      "GET /v1/status",
    ])
    unresolved.map(&.resolution).uniq!.should eq([{"prefix" => "unresolved"}])
  end

  it "reports a prefix read in full at its own declaration without a mark" do
    resolved = tester.endpoints.reject(&.resolution).map { |ep| "#{ep.method} #{ep.url}" }.sort!
    resolved.should eq([
      "GET /api/v2/extra/e",
      "GET /case/c",
      "GET /case2/c2",
      "GET /lita/one",
      "GET /pkgp/pk",
      "GET /s1/s2/straight",
      "GET /sel/s",
      "GET /typ/t",
    ])
  end

  it "never borrows a same-named binding from another scope" do
    urls = tester.endpoints.map(&.url)
    %w[/status /lita/status /lita/two /lita/param /m /pkgp/c /pkgp/s /pkgp/t /pkgp/recv /pkgp/c2 /case/c2 /rv/loop].each do |wrong|
      urls.should_not contain(wrong)
    end
  end
end
