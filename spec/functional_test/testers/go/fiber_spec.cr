require "../../func_spec.cr"

expected_endpoints = [
  Endpoint.new("/info", "GET", [
    Param.new("sort", "", "query"),
  ]),
  Endpoint.new("/update", "POST", [
    Param.new("name", "", "form"),
    Param.new("auth", "", "cookie"),
    Param.new("X-API-Key", "", "header"),
  ]),
  Endpoint.new("/secret.html", "GET"),
  Endpoint.new("/secret.html", "HEAD"),
  Endpoint.new("/admin/v1/assets/secret.html", "GET"),
  Endpoint.new("/admin/v1/assets/secret.html", "HEAD"),
  Endpoint.new("/ws", "GET"),
  Endpoint.new("/admin/users", "GET"),
  Endpoint.new("/admin/v1/migration", "GET"),
  Endpoint.new("/update-put", "PUT"),
  Endpoint.new("/delete-item", "DELETE"),
  Endpoint.new("/multiline", "GET", [
    Param.new("ml_param", "", "query"),
  ]),
  # handlers.go: PATCH method with path param
  Endpoint.new("/items/:id", "PATCH", [
    Param.new("id", "", "path"),
  ]),
  # handlers.go: multiple query params
  Endpoint.new("/search", "GET", [
    Param.new("q", "", "query"),
    Param.new("page", "", "query"),
    Param.new("limit", "", "query"),
  ]),
  # handlers.go: handler reference (non-inline)
  Endpoint.new("/healthz", "GET"),
  # handlers.go: deeply nested groups
  Endpoint.new("/api/v2/status", "GET"),
  # Fiber optional path param: `?` is an optional marker, not part of the name.
  Endpoint.new("/geo/:ip?", "GET", [
    Param.new("ip", "", "path"),
  ]),
  # handlers.go: POST with form and header
  Endpoint.new("/upload", "POST", [
    Param.new("file_name", "", "form"),
    Param.new("Content-Length", "", "header"),
  ]),
  # handlers.go: JSON body binding via c.BodyParser
  Endpoint.new("/inventory", "POST", [
    Param.new("body", "", "json"),
  ]),
  # server.go: HTTP QUERY routes (RFC 10008)
  Endpoint.new("/query-search", "QUERY", [
    Param.new("body", "", "json"),
    Param.new("filter", "", "query"),
  ]),
  Endpoint.new("/query-method-const", "QUERY"),
  Endpoint.new("/query-string-verb", "QUERY"),
  Endpoint.new("/admin/query-group", "QUERY"),
  # handlers.go: one handler on `/short` and `/short/:word`
  Endpoint.new("/short", "GET"),
  Endpoint.new("/short/:word", "GET", [
    Param.new("word", "", "path"),
  ]),
]

tester = FunctionalTester.new("fixtures/go/fiber/", {
  :techs     => 1,
  :endpoints => expected_endpoints.size,
}, expected_endpoints)
tester.perform_tests

# `c.GetRespHeader(...)` and `c.Vary(...)` act on the response.
it "does not read fiber response headers as request params", tags: "functional" do
  update = tester.endpoints.find! { |endpoint| endpoint.url == "/update" }
  update.params.map(&.name).should_not contain("X-Resp-Only")
  update.params.map(&.name).should_not contain("Vary")
end

# A path parameter the shared handler reads exists only on the route with its slot.
it "does not give a route a path parameter it has no slot for", tags: "functional" do
  short = tester.endpoints.find! { |endpoint| endpoint.url == "/short" }
  short.params.map(&.name).should_not contain("word")
end
