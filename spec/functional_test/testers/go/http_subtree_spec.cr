require "../../func_spec.cr"
require "../../../../src/cli/inspect"

# A ServeMux pattern ending in `/` serves its subtree and is tagged so, which
# `noir trace` reads; `/exact/{$}` is reported as `/exact/` but serves only
# that path, so it carries no tag.
expected_endpoints = [
  Endpoint.new("/exact/", "GET"),
  Endpoint.new("/exact/", "HEAD"),
  Endpoint.new("/reader/api/0/", "GET"),
  Endpoint.new("/reader/api/0/", "HEAD"),
  Endpoint.new("/api/v1/users", "GET"),
  Endpoint.new("/api/v1/users", "HEAD"),
  Endpoint.new("/teams/{team}/assets/", "GET", [Param.new("team", "", "path")]),
  Endpoint.new("/teams/{team}/assets/", "HEAD", [Param.new("team", "", "path")]),
  Endpoint.new("/teams/{team}/summary/", "GET", [Param.new("team", "", "path")]),
  Endpoint.new("/teams/{team}/summary/", "HEAD", [Param.new("team", "", "path")]),
  Endpoint.new("/files/{path...}", "GET"),
  Endpoint.new("/files/{path...}", "HEAD"),
  Endpoint.new("/bridge/{path...}", "CONNECT"),
  Endpoint.new("/bridge-exact/name", "CONNECT"),
  Endpoint.new("/protocol", "TRACE"),
]

tester = FunctionalTester.new("fixtures/go/http_subtree/", {
  :techs     => 1,
  :endpoints => expected_endpoints.size,
}, expected_endpoints)
tester.perform_tests

describe "net/http subtree patterns", tags: "functional" do
  it "tags a subtree pattern, not an exact {$} one, and trace serves only the subtree" do
    endpoints = tester.app.endpoints
    tagged = endpoints.select { |ep| ep.tags.any? { |t| t.name == "go-http-path-type" && t.description == "subtree" } }
    tagged.map(&.url).uniq!.sort!.should eq(["/reader/api/0/", "/teams/{team}/assets/"])
    Noir::CLI::Inspect.trace(endpoints, "GET", "/reader/api/0/stream/contents").map { |m| {m.endpoint.url, m.matched_by} }.should eq([{"/reader/api/0/", "prefix"}])
    Noir::CLI::Inspect.trace(endpoints, "GET", "/exact/x").should be_empty
    Noir::CLI::Inspect.trace(endpoints, "GET", "/exact/").map(&.matched_by).should eq(["exact"])
  end

  it "matches parameterized subtrees and preserves required trailing slashes" do
    endpoints = tester.app.endpoints
    Noir::CLI::Inspect.trace(endpoints, "GET", "/teams/eng/assets/a/b").map { |m| {m.endpoint.url, m.matched_by} }.should eq([{"/teams/{team}/assets/", "prefix"}])
    Noir::CLI::Inspect.trace(endpoints, "GET", "/teams/eng/summary/").map(&.endpoint.url).should eq(["/teams/{team}/summary/"])
    ["/reader/api/0", "/exact", "/api/v1/users/", "/teams/eng/assets", "/teams/eng/summary", "/teams/eng/summary/a"].each do |path|
      Noir::CLI::Inspect.trace(endpoints, "GET", path).should be_empty, path
    end
  end

  it "requires the slash before a zero-segment rest wildcard" do
    endpoints = tester.app.endpoints
    Noir::CLI::Inspect.trace(endpoints, "GET", "/files").should be_empty
    ["/files/", "/files/a/b"].each do |path|
      Noir::CLI::Inspect.trace(endpoints, "GET", path).map(&.matched_by).should eq(["wildcard"]), path
    end
  end

  it "honors path cleanup redirects and the ServeMux exception for CONNECT" do
    endpoints = tester.app.endpoints
    ["/api//v1/users", "https://example.test/api//v1/users?x=1", "/teams/./summary/", "/files/a/../b", "/files/.", "/files/.."].each do |path|
      Noir::CLI::Inspect.trace(endpoints, "GET", path).should be_empty, path
    end
    Noir::CLI::Inspect.trace(endpoints, "GET", "/teams/%2E/summary/").map(&.endpoint.url).should eq(["/teams/{team}/summary/"])
    Noir::CLI::Inspect.trace(endpoints, "GET", "/files/a/%2e%2e/b").map(&.endpoint.url).should eq(["/files/{path...}"])
    ["/bridge//a", "/bridge/a/../b"].each do |path|
      Noir::CLI::Inspect.trace(endpoints, "CONNECT", path).map(&.endpoint.url).should eq(["/bridge/{path...}"]), path
      Noir::CLI::Inspect.trace(endpoints, nil, path).map(&.endpoint.method).should eq(["CONNECT"]), path
    end
    Noir::CLI::Inspect.trace(endpoints, "CONNECT", "/bridge-exact/name").map(&.endpoint.url).should eq(["/bridge-exact/name"])
    Noir::CLI::Inspect.trace(endpoints, "CONNECT", "/bridge-exact//name").should be_empty
    Noir::CLI::Inspect.trace(endpoints, "TRACE", "/protocol").map(&.endpoint.url).should eq(["/protocol"])
  end
end
