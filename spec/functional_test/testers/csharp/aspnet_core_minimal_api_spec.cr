require "../../func_spec.cr"

expected_endpoints = [
  Endpoint.new("/named", "GET", [Param.new("q", "", "query")]),
  Endpoint.new("/one", "GET", [
    Param.new("y", "", "query"),
  ]),
  Endpoint.new("/two", "POST", [
    Param.new("z", "", "query"),
  ]),
  Endpoint.new("/chain/tail", "GET"),
  Endpoint.new("/smile-(", "GET", [
    Param.new("a", "", "query"),
  ]),
  Endpoint.new("/literal-defaults", "GET", [
    Param.new("prefix", "", "query"),
    Param.new("separator", "", "query"),
    Param.new("delimiter", "", "query"),
    Param.new("limit", "", "query"),
  ]),
  Endpoint.new("/after-smile", "PUT", [
    Param.new("q", "", "query"),
  ]),
  Endpoint.new("/users", "GET"),
  Endpoint.new("/users/{id}", "GET", [
    Param.new("id", "", "path"),
  ]),
  Endpoint.new("/users", "POST", [
    Param.new("name", "", "json"),
  ]),
  Endpoint.new("/users/{id}", "PUT", [
    Param.new("id", "", "path"),
    Param.new("name", "", "json"),
  ]),
  Endpoint.new("/users/{id}", "DELETE", [
    Param.new("id", "", "path"),
    Param.new("soft", "", "query"),
  ]),
  Endpoint.new("/users/{id}", "PATCH", [
    Param.new("id", "", "path"),
    Param.new("X-Trace-Id", "", "header"),
    Param.new("sid", "", "cookie"),
  ]),
  Endpoint.new("/fallback", "ANY"),
  Endpoint.new("/bulk", "PUT"),
  Endpoint.new("/bulk", "PATCH"),
  # QUERY (RFC 10008): HttpMethods.Query, a bare "QUERY" literal, and QUERY
  # alongside another verb in the same MapMethods array.
  Endpoint.new("/search", "QUERY", [
    Param.new("keyword", "", "json"),
  ]),
  Endpoint.new("/search-legacy", "QUERY"),
  Endpoint.new("/lookup", "GET"),
  Endpoint.new("/lookup", "QUERY"),
  Endpoint.new("/api/v1/products/{sku}", "GET", [
    Param.new("sku", "", "path"),
    Param.new("X-Mode", "", "header"),
  ]),
  Endpoint.new("/nested/v2/orders", "POST", [
    Param.new("id", "", "json"),
  ]),
  Endpoint.new("/inline/submit", "POST", [
    Param.new("name", "", "json"),
  ]),
  # `async context => …` is the RequestDelegate overload: `context` is the
  # HttpContext, not a query value.
  Endpoint.new("/raw", "GET"),
  Endpoint.new("/webhook", "POST", [
    Param.new("secret", "", "json"),
    Param.new("orderId", "", "json"),
  ]),
  Endpoint.new("/webhook-bound", "POST", [
    Param.new("secret", "", "json"),
    Param.new("orderId", "", "json"),
  ]),
  Endpoint.new("/webhook-named", "POST", [
    Param.new("event_type", "", "json"),
  ]),
  Endpoint.new("/webhook-context", "POST", [
    Param.new("secret", "", "json"),
    Param.new("orderId", "", "json"),
  ]),
  Endpoint.new("/webhook-nonrequest", "POST"),
]

tester = FunctionalTester.new("fixtures/csharp/aspnet_core_minimal_api/", {
  :techs     => 1,
  :endpoints => expected_endpoints.size,
}, expected_endpoints)

tester.perform_tests

describe "ASP.NET Core Minimal API analyzer edge cases", tags: "functional" do
  it "does not register routes written inside comments" do
    tester.app.endpoints.any?(&.url.includes?("doc-only")).should be_false
    tester.app.endpoints.any?(&.url.includes?("commented-out")).should be_false
  end

  it "drops an untyped lambda parameter instead of reporting it as a query param" do
    raw = tester.app.endpoints.find { |e| e.url == "/raw" && e.method == "GET" }
    raw.should_not be_nil
    raw.as(Endpoint).params.empty?.should be_true
  end

  it "marks minimal API routes with the dedicated technology" do
    users = tester.app.endpoints.find { |e| e.url == "/users" && e.method == "GET" }
    users.should_not be_nil
    users.as(Endpoint).details.technology.should eq "cs_aspnet_core_minimal_api"
  end

  it "recognizes QUERY (RFC 10008) from HttpMethods.Query and the bare literal in MapMethods" do
    search = tester.app.endpoints.find! { |e| e.url == "/search" && e.method == "QUERY" }
    search.params.map(&.name).should eq(["keyword"])
    search.params.first.param_type.should eq "json"

    tester.app.endpoints.any? { |e| e.url == "/search-legacy" && e.method == "QUERY" }.should be_true
  end

  it "keeps each registration's params to itself" do
    one = tester.app.endpoints.find! { |e| e.url == "/one" && e.method == "GET" }
    one.params.map(&.name).should eq ["y"]
    after = tester.app.endpoints.find! { |e| e.url == "/after-smile" && e.method == "PUT" }
    after.params.map(&.name).should eq ["q"]
  end

  it "keeps QUERY alongside another verb in the same MapMethods array" do
    tester.app.endpoints.count { |e| e.url == "/lookup" }.should eq 2
    %w[GET QUERY].each do |verb|
      tester.app.endpoints.any? { |e| e.url == "/lookup" && e.method == verb }.should be_true
    end
  end
end
