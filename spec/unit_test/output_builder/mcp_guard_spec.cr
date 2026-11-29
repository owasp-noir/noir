require "../../spec_helper"
require "../../../src/output_builder/common"
require "../../../src/output_builder/curl"
require "../../../src/output_builder/httpie"
require "../../../src/output_builder/powershell"
require "../../../src/output_builder/oas2"
require "../../../src/output_builder/oas3"
require "../../../src/output_builder/postman"
require "../../../src/output_builder/mermaid"
require "../../../src/models/endpoint"
require "../../../src/utils/utils"

# MCP endpoints (protocol "mcp") are tools, resources and prompts a client
# reaches over JSON-RPC. Nobody can send one as an HTTP request, so the
# HTTP-shaped formats skip them while the inventory formats keep them.
describe "mcp endpoint guards" do
  options = {
    "debug"   => YAML::Any.new(false),
    "verbose" => YAML::Any.new(false),
    "color"   => YAML::Any.new(false),
    "nolog"   => YAML::Any.new(false),
    "output"  => YAML::Any.new(""),
    "url"     => YAML::Any.new(""),
  }

  http = Endpoint.new("/api/users", "GET")
  tool = Endpoint.new("mcp://demo/tools/read_file", "MCP")
  tool.protocol = "mcp"
  tool.push_param(Param.new("path", "", "json"))
  resource = Endpoint.new("mcp://demo/resources/user_profile", "MCP")
  resource.protocol = "mcp"
  resource.push_param(Param.new("user_id", "", "path"))
  resource.metadata = {"kind" => "resource", "server" => "demo", "uri" => "users://{user_id}/profile"}
  cli = Endpoint.new("cli://mytool/serve", "CLI")
  cli.protocol = "cli"
  endpoints = [http, tool, resource, cli]

  it "Endpoint#mcp? identifies the mcp protocol only" do
    http.mcp?.should be_false
    cli.mcp?.should be_false
    tool.mcp?.should be_true
    resource.mcp?.should be_true
  end

  it "Endpoint#non_http? covers mcp" do
    tool.non_http?.should be_true
    http.non_http?.should be_false
  end

  {% for builder in %w[OutputBuilderCurl OutputBuilderHttpie OutputBuilderPowershell] %}
    it "{{ builder.id }} output excludes mcp endpoints but keeps HTTP" do
      builder = {{ builder.id }}.new(options)
      builder.io = IO::Memory.new
      builder.print(endpoints)
      out = builder.io.to_s
      out.should contain("/api/users")
      out.should_not contain("mcp://")
      out.should_not contain("read_file")
    end
  {% end %}

  {% for builder in %w[OutputBuilderOas2 OutputBuilderOas3] %}
    it "{{ builder.id }} output excludes mcp endpoints from paths" do
      builder = {{ builder.id }}.new(options)
      builder.io = IO::Memory.new
      builder.print(endpoints)
      paths = JSON.parse(builder.io.to_s)["paths"].as_h.keys
      paths.should eq(["/api/users"])
    end
  {% end %}

  it "Postman output excludes mcp endpoints" do
    builder = OutputBuilderPostman.new(options)
    builder.io = IO::Memory.new
    builder.print(endpoints)
    out = builder.io.to_s
    out.should contain("/api/users")
    out.should_not contain("mcp://")
  end

  it "plain output lists them with the arguments, the resource URI and no protocol badge" do
    builder = OutputBuilderCommon.new(options)
    builder.io = IO::Memory.new
    builder.print(endpoints)
    out = builder.io.to_s
    out.should contain("MCP mcp://demo/tools/read_file")
    out.should contain(%({"path":""}))
    out.should contain("MCP mcp://demo/resources/user_profile")
    out.should contain("path: user_id")
    out.should contain("uri: users://{user_id}/profile")
    out.should_not contain("[mcp]")
    # `kind` and `server` are already in the address.
    out.should_not contain("kind:")
  end

  it "mermaid output nests them under mcp, not a mangled scheme segment" do
    builder = OutputBuilderMermaid.new(options)
    builder.io = IO::Memory.new
    builder.print(endpoints)
    out = builder.io.to_s
    out.should contain("mcp")
    out.should contain("read_file")
    out.should_not contain("mcp:")
  end
end
