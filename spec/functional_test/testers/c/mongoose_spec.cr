require "../../func_spec.cr"

ws = Endpoint.new("/websocket", "GET")
ws.protocol = "ws"

expected_endpoints = [
  Endpoint.new("/values", "GET", [
    Param.new("version", "", "json"),
    Param.new("item", "", "json"),
  ]),
  # Method from the same `if` condition; params from the helper it calls.
  Endpoint.new("/api/login", "POST", [
    Param.new("Authorization", "", "header"),
    Param.new("username", "", "form"),
  ]),
  # Method from the branch body; JSON keys read by the helper.
  Endpoint.new("/api/settings/set", "PUT", [
    Param.new("brightness", "", "json"),
    Param.new("device_name", "", "json"),
  ]),
  # Chained `#define`d URI.
  Endpoint.new("/api/stats", "GET", [Param.new("page", "", "query")]),
  # `#` (match anything) becomes `*`.
  Endpoint.new("/files/*", "GET"),
  ws,
  # Mongoose 6.x.
  Endpoint.new("/api/v1/status", "GET", [Param.new("verbose", "", "query")]),
  # `handler MG_UD_ARG(NULL)` resolves to the handler.
  Endpoint.new("/api/v1/sum", "POST", [Param.new("n1", "", "form")]),
  Endpoint.new("/api/v1/broken", "GET"),
]

tester = FunctionalTester.new("fixtures/c/mongoose/", {
  :techs     => 1,
  :endpoints => expected_endpoints.size,
}, expected_endpoints)

tester.perform_tests

describe "Mongoose route edge cases", tags: "functional" do
  it "skips comments, non-URI matches and the vendored library" do
    urls = tester.app.endpoints.map(&.url)
    urls.should_not contain("/commented")
    urls.should_not contain("/home/security/alarm")
    urls.should_not contain("/vendored")
  end
end
