require "../../func_spec.cr"

def civetweb_ws(url)
  endpoint = Endpoint.new(url, "GET")
  endpoint.protocol = "ws"
  endpoint
end

expected_endpoints = [
  # One C handler dispatching on request_method: one endpoint per method.
  Endpoint.new("/res/*/*", "GET", [Param.new("limit", "", "query")]),
  Endpoint.new("/res/*/*", "PUT", [Param.new("Content-Type", "", "header")]),
  Endpoint.new("/res/*/*", "POST", [Param.new("Content-Type", "", "header")]),
  Endpoint.new("/res/*/*", "DELETE"),
  Endpoint.new("/exit", "GET"),
  # `$` end anchor dropped.
  Endpoint.new("/cookie", "GET", [
    Param.new("Cookie", "", "header"),
    Param.new("first", "", "cookie"),
  ]),
  civetweb_ws("/websocket"),
  # C++ wrapper: handleGet/handlePost overrides are the methods.
  Endpoint.new("/data", "GET", [Param.new("id", "", "query")]),
  Endpoint.new("/data", "POST", [Param.new("id", "", "query")]),
  Endpoint.new("/status", "GET"),
  civetweb_ws("/ws"),
  # Only `handleAll` overridden: every verb.
  Endpoint.new("/all", "GET"),
  Endpoint.new("/all", "POST"),
  Endpoint.new("/all", "PUT"),
  Endpoint.new("/all", "DELETE"),
  Endpoint.new("/all", "PATCH"),
  Endpoint.new("/all", "HEAD"),
  Endpoint.new("/all", "OPTIONS"),
]

tester = FunctionalTester.new("fixtures/c/civetweb/", {
  :techs     => 1,
  :endpoints => expected_endpoints.size,
}, expected_endpoints)

tester.perform_tests

describe "CivetWeb route edge cases", tags: "functional" do
  it "skips extension patterns and auth handlers" do
    urls = tester.app.endpoints.map(&.url)
    urls.any?(&.includes?("foo")).should be_false
    urls.should_not contain("/protected")
  end
end
