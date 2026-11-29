require "spec"
require "../../../src/miniparsers/mcp_extractor_ts"

describe Noir::TreeSitterMcpExtractor do
  it "reads the first schema in wrappers and ignores function bodies and chained metadata" do
    source = <<-TS
      const config = {
        inputSchema: z.preprocess(
          () => z.object({ notAnArgument: z.string() }),
          z.strictObject({ "actual-key": z.string(), short }).describe("label"),
          z.object({ ignored: z.string() })
        ).strict()
      };
      (context as McpServer).registerTool("wrapped", config, callback);
      context.registerTool("factory", {inputSchema: makeUnknown({ notASchema: true })}, callback);
      context.registerTool("empty", {inputSchema: {type: "object", additionalProperties: false}}, callback);
      TS

    result = Noir::TreeSitterMcpExtractor.extract(source, in_package: true).not_nil!
    result.registrations.map { |entry| {entry.name, entry.params} }.should eq([
      {"wrapped", ["actual-key", "short"]},
      {"factory", [] of String},
      {"empty", [] of String},
    ])
  end

  it "locates class and object callback references and collects their callees" do
    source = <<-TS
      const callbacks = { run() { runTask(); } };
      class ToolService {
        install() {
          this.server.tool("run", callbacks.run);
          this.server.registerTool("read", {}, this.read);
        }
        read() { readTask(); }
      }
      TS

    result = Noir::TreeSitterMcpExtractor.extract(source, in_package: true, include_callees: true).not_nil!
    result.registrations.map { |entry| {entry.handler.try(&.line), entry.callees.map(&.[0])} }.should eq([
      {1, ["runTask"]}, {7, ["readTask"]},
    ])
  end

  it "distinguishes legacy annotations, a shape followed by annotations, and non-calls" do
    source = <<-TS
      import type { McpServer } from "@modelcontextprotocol/server";
      function run() {}
      const notACallback = {};
      context.tool("hints", "Description", { "idempotentHint": true, openWorldHint: false }, run);
      context.tool("hint-parameter", { title: z.string() }, { readOnlyHint: true }, run);
      context.tool("title-parameter", { title: z.string() }, run);
      context["resource"]("valid", "sample://{id}", /* metadata */ {}, run);
      tool("bare", run);
      context.tool("invalid", notACallback);
      context.prompt(34, run);
      context.resource("missing-uri", run);
      TS

    result = Noir::TreeSitterMcpExtractor.extract(source).not_nil!
    result.registrations.map { |entry| {entry.name, entry.params, entry.uri, entry.handler.try(&.line)} }.should eq([
      {"hints", [] of String, nil, 2},
      {"hint-parameter", ["title"], nil, 2},
      {"title-parameter", ["title"], nil, 2},
      {"valid", [] of String, "sample://{id}", 2},
    ])
  end

  it "marks mutable, shadowed, cyclic and computed names unresolved" do
    source = <<-'TS'
      const ToolName = "outside";
      const cycle = cycle;
      let mutable = "mutable";
      function install(ToolName: string, run: () => void) {
        context.tool(ToolName, run);
        context.registerTool(cycle, {}, run);
        context.registerTool(mutable, {}, run);
        context.registerTool(`${ToolName}-suffix`, {}, run);
      }
      context.registerTool(`literal\x2d\${kept}`, {}, () => {});
      TS

    result = Noir::TreeSitterMcpExtractor.extract(source, in_package: true).not_nil!
    result.registrations.map { |entry| {entry.name, entry.name_resolved} }.should eq([
      {"ToolName", false}, {"cycle", false}, {"mutable", false}, {"dynamic", false},
      {"literal-${kept}", true},
    ])
    result.registrations.first.handler.try(&.line).should be_nil
  end

  it "requires an SDK Tool import or list-schema reference for nonliteral low-level names" do
    declarations = <<-TS
      const group = [
        { name: "literal", inputSchema: {} },
        { name: toolName, inputSchema: { type: "object", properties: { query: {} } } },
        { name: event.name, inputSchema: {}, payloadSchema: {} },
      ];
      TS
    decoys = <<-TS
      import type { Tool } from "some-other-library";
      const hint = "ListToolsRequestSchema";
      // import type { Tool } from "@modelcontextprotocol/server";
      TS
    unproven = Noir::TreeSitterMcpExtractor.extract(declarations + "\n" + decoys, in_package: true).not_nil!
    unproven.registrations.map(&.name).should eq(["literal"])

    evidence = [
      %(import type { Tool as SdkTool } from "@modelcontextprotocol/server";),
      %(import { type Tool as SdkTool } from "@modelcontextprotocol/sdk/types.js";),
      "server.setRequestHandler(types.ListToolsRequestSchema, listTools);",
    ]
    evidence.each do |proof|
      result = Noir::TreeSitterMcpExtractor.extract(proof + "\n" + declarations, in_package: true).not_nil!
      result.registrations.map { |entry| {entry.name, entry.name_resolved, entry.params} }.should eq([
        {"literal", true, [] of String},
        {"toolName", false, ["query"]},
        {"dynamic", false, [] of String},
      ])
      result.registrations.all?(&.handler.nil?).should be_true
    end
  end

  it "uses direct import scope in a workspace package and accepts resource templates by shape" do
    source = <<-TS
      const address = new ResourceTemplate("catalog://{id}", {});
      const callback = async () => {};
      context.registerResource("catalog", address, {}, callback);
      context.tool("legacy", callback);
      TS
    workspace = Noir::TreeSitterMcpExtractor.extract(source, via_workspace: true).not_nil!
    workspace.registrations.map { |entry| {entry.name, entry.uri} }.should eq([{"catalog", "catalog://{id}"}])

    direct = %(import type { McpServer } from "@modelcontextprotocol/server";)
    result = Noir::TreeSitterMcpExtractor.extract(direct + "\n" + source, via_workspace: true).not_nil!
    result.registrations.map(&.name).should eq(["catalog", "legacy"])
  end

  it "reads a default export through one import but does not follow re-exports" do
    imports = ->(name : String) do
      case name
      when "schema"
        Noir::TreeSitterMcpExtractor::Import.new(
          "const shape = { field: z.string() }; export default z.object(shape);", "schema.ts", nil)
      when "unread"
        Noir::TreeSitterMcpExtractor::Import.new("export { name } from './other.js';", "barrel.ts", "name")
      end
    end
    source = <<-TS
      server.registerTool(unread, { inputSchema: schema.shape }, () => {});
      TS

    registration = Noir::TreeSitterMcpExtractor.extract(source, in_package: true, imports: imports).not_nil!.registrations.first
    registration.name.should eq("unread")
    registration.name_resolved.should be_false
    registration.params.should eq(["field"])
  end

  it "requires a real SDK import outside a package and accepts a type import" do
    source = <<-TS
      // import { McpServer } from "@modelcontextprotocol/server";
      const decoy = 'import type { McpServer } from "@modelcontextprotocol/server"';
      server.registerPrompt("read", {}, () => {});
      TS

    Noir::TreeSitterMcpExtractor.extract(source).should be_nil
    Noir::TreeSitterMcpExtractor.extract(source + "\n" + %(import type { McpServer } from "@modelcontextprotocol/server";))
      .not_nil!.registrations.map(&.name).should eq(["read"])
  end
end
