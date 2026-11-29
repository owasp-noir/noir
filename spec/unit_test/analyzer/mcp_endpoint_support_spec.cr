require "../../spec_helper"
require "../../../src/analyzer/engines/mcp_endpoint_support"
require "../../../src/optimizer/optimizer"
require "../../../src/models/logger"
require "../../../src/cli/inspect"
require "../../../src/cli/commands/trace"

private class McpEndpointProbe
  include McpEndpointSupport
end

describe McpEndpointSupport do
  support = McpEndpointProbe.new

  describe "#mcp_segment" do
    it "keeps letters, digits and ._~- and folds the rest into one dash" do
      support.mcp_segment("read_file").should eq("read_file")
      support.mcp_segment("Demo Server").should eq("Demo-Server")
      support.mcp_segment("acme/fetch").should eq("acme-fetch")
      support.mcp_segment("  weather?v=2#x ").should eq("weather-v-2-x")
      support.mcp_segment("날씨 서버").should eq("날씨-서버")
    end

    it "is nil when nothing usable is left" do
      support.mcp_segment(nil).should be_nil
      support.mcp_segment("").should be_nil
      support.mcp_segment(" / ").should be_nil
    end
  end

  describe "#mcp_server_segment" do
    it "prefers the declared name, then the binding, then the default" do
      support.mcp_server_segment("demo", "mcp").should eq("demo")
      support.mcp_server_segment(nil, "mcp").should eq("mcp")
      support.mcp_server_segment("  ", "billing_server").should eq("billing_server")
      support.mcp_server_segment(nil).should eq("server")
    end
  end

  describe "#mcp_uri_params" do
    it "reads path variables, query variables and modifiers" do
      support.mcp_uri_params("users://{user_id}/posts/{post_id}").map { |param| {param.name, param.param_type} }
        .should eq([{"user_id", "path"}, {"post_id", "path"}])
      support.mcp_uri_params("search://docs{?q,page}").map { |param| {param.name, param.param_type} }
        .should eq([{"q", "query"}, {"page", "query"}])
      support.mcp_uri_params("file:///{path*}").map(&.name).should eq(["path"])
      support.mcp_uri_params("repo://{+ref}/{name:3}").map(&.name).should eq(["ref", "name"])
    end

    it "reports each variable once and nothing for a fixed URI" do
      support.mcp_uri_params("a://{id}/b/{id}").size.should eq(1)
      support.mcp_uri_params("config://app/settings").should be_empty
      support.mcp_uri_params("broken://{}/x").should be_empty
    end
  end

  describe "#mcp_endpoint" do
    it "builds a tool endpoint" do
      endpoint = support.mcp_endpoint("tool", "read_file", "server.py", 12,
        params: [Param.new("path", "", "json")], server: "Demo Server", server_fallback: "mcp")
      endpoint.url.should eq("mcp://Demo-Server/tools/read_file")
      endpoint.method.should eq("MCP")
      endpoint.protocol.should eq("mcp")
      endpoint.mcp?.should be_true
      endpoint.params.map { |param| {param.name, param.param_type} }.should eq([{"path", "json"}])
      endpoint.details.code_paths.map { |code_path| {code_path.path, code_path.line} }.should eq([{"server.py", 12}])
      endpoint.metadata.should eq({"kind" => "tool", "server" => "Demo Server"})
      endpoint.resolution.should be_nil
    end

    it "adds a resource's URI variables and keeps the template" do
      endpoint = support.mcp_endpoint("resource", "user_profile", "server.py", 3,
        params: [Param.new("user_id", "", "path")], server_fallback: "mcp", uri: "users://{user_id}/profile{?verbose}")
      endpoint.url.should eq("mcp://mcp/resources/user_profile")
      endpoint.params.map { |param| {param.name, param.param_type} }.should eq([{"user_id", "path"}, {"verbose", "query"}])
      endpoint.metadata.should eq({"kind" => "resource", "uri" => "users://{user_id}/profile{?verbose}"})
    end

    it "keeps the registered name when the URL had to alter it" do
      endpoint = support.mcp_endpoint("prompt", "Code Review", "prompts.ts", 1)
      endpoint.url.should eq("mcp://server/prompts/Code-Review")
      endpoint.metadata.should eq({"kind" => "prompt", "name" => "Code Review"})
    end

    it "reports a tool whose name was not read, marked unresolved" do
      endpoint = support.mcp_endpoint("tool", "RESOLVE_LIBRARY_ID_TOOL", "index.ts", 345, server: "ctx", name_resolved: false)
      endpoint.url.should eq("mcp://ctx/tools/{RESOLVE_LIBRARY_ID_TOOL}")
      endpoint.resolution.should eq({"name" => "unresolved"})
      endpoint.metadata.should eq({"kind" => "tool", "server" => "ctx"})
    end
  end

  it "caps the expression shown for an unread name" do
    expression = "buildName({ prefix: env.PREFIX, parts: [alpha, beta, gamma, delta, epsilon, zeta] })"
    endpoint = support.mcp_endpoint("tool", expression, "index.ts", 1, name_resolved: false)
    segment = endpoint.url.lchop("mcp://server/tools/")
    segment.should eq("{buildName-prefix-env.PREFIX-parts-alpha-beta-gamma-delta-epsilon}")
    segment.size.should be <= McpEndpointSupport::MCP_UNREAD_NAME_MAX + 2

    # A resolved name is the tool's real name and is never cut.
    long_name = "a" * 100
    support.mcp_endpoint("tool", long_name, "index.ts", 1).url.should eq("mcp://server/tools/#{long_name}")
  end

  it "the optimizer adds no path parameter for a brace segment of an mcp URL" do
    endpoint = support.mcp_endpoint("tool", "TOOL_NAME", "index.ts", 1, name_resolved: false)
    optimized = EndpointOptimizer.new(NoirLogger.new(false, false, false, true), create_test_options).optimize([endpoint])
    optimized.size.should eq(1)
    optimized[0].url.should eq("mcp://server/tools/{TOOL_NAME}")
    optimized[0].method.should eq("MCP")
    optimized[0].params.should be_empty
  end

  describe "noir trace target" do
    it "accepts the MCP verb in both spellings and a bare mcp:// address" do
      target, rest = Noir::CLI::TraceCommand.parse_target(["mcp mcp://demo/tools/add", "./app"])
      target.not_nil!.method.should eq("MCP")
      target.not_nil!.path.should eq("mcp://demo/tools/add")
      rest.should eq(["./app"])

      target, _ = Noir::CLI::TraceCommand.parse_target(["MCP", "mcp://demo/tools/add"])
      target.not_nil!.method.should eq("MCP")

      target, _ = Noir::CLI::TraceCommand.parse_target(["mcp://demo/tools/add"])
      target.not_nil!.method.should be_nil
      target.not_nil!.path.should eq("mcp://demo/tools/add")
    end

    it "keeps MCP out of the probe matchers' verb list" do
      endpoint_method_token?("mcp").should be_false
      endpoint_method_token?("cli").should be_true
    end
  end
end
