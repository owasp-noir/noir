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
      import type { McpServer } from "@modelcontextprotocol/server";
      const callbacks = { run() { runTask(); } };
      class ToolService {
        server: McpServer;
        install() {
          this.server.tool("run", callbacks.run);
          this.server.registerTool("read", {}, this.read);
        }
        read() { readTask(); }
      }
      TS

    result = Noir::TreeSitterMcpExtractor.extract(source, in_package: true, include_callees: true).not_nil!
    result.registrations.map { |entry| {entry.handler.try(&.line), entry.callees.map(&.[0])} }.should eq([
      {2, ["runTask"]}, {9, ["readTask"]},
    ])
  end

  it "distinguishes legacy annotations, a shape followed by annotations, and non-calls" do
    source = <<-TS
      import type { McpServer } from "@modelcontextprotocol/server";
      function run() {}
      let context: McpServer;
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
      const context = new McpServer();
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
      {"ToolName", false}, {"cycle", false}, {"mutable", false}, {"`${ToolName}-suffix`", false},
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
        {"event.name", false, [] of String},
      ])
      result.registrations.all?(&.handler.nil?).should be_true
    end
  end

  it "uses direct import scope in a workspace package and accepts resource templates by shape" do
    source = <<-TS
      const address = new ResourceTemplate("catalog://{id}", {});
      const callback = async () => {};
      let context: McpServer;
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
    imports = ->(specifier : String) do
      case specifier
      when "./schema.js"
        Noir::TreeSitterMcpExtractor::Import.new(
          "const shape = { field: z.string() }; export default z.object(shape);", "schema.ts")
      when "./barrel.js"
        Noir::TreeSitterMcpExtractor::Import.new("export { name } from './other.js';", "barrel.ts")
      end
    end
    source = <<-TS
      import schema from "./schema.js";
      import { name as unread } from "./barrel.js";
      server.registerTool(unread, { inputSchema: schema.shape }, () => {});
      TS

    registration = Noir::TreeSitterMcpExtractor.extract(source, in_package: true, imports: imports).not_nil!.registrations.first
    registration.name.should eq("unread")
    registration.name_resolved.should be_false
    registration.params.should eq(["field"])
  end

  it "resolves local and imported object and enum members while preserving unread expressions" do
    imports = ->(specifier : String) do
      if specifier == "./names.js"
        Noir::TreeSitterMcpExtractor::Import.new(
          %(export enum Names { Add = "add" } export const Objects = { Read: "read" } as const;), "names.ts")
      end
    end
    source = <<-TS
      import { Names as ImportedEnum, Objects } from "./names.js";
      import type { Tool } from "@modelcontextprotocol/server";
      const Local = { Echo: "echo" } as const;
      enum LocalEnum { Write = "write" }
      server.registerTool(Local.Echo, {}, cb);
      server.registerTool(LocalEnum["Write"], {}, cb);
      server.registerTool(ImportedEnum.Add, {}, cb);
      server.registerTool(Objects.Read, {}, cb);
      server.registerTool(Unread.ONE, {}, cb);
      server.registerTool(Unread.TWO, {}, cb);
      server.registerTool(makeName(), {}, cb);
      server.registerTool(`tool-${suffix}`, {}, cb);
      const tools: Tool[] = [{name: Unread.THREE, inputSchema: {}}, {name: ImportedEnum.Add, inputSchema: {}}];
      TS

    result = Noir::TreeSitterMcpExtractor.extract(source, imports: imports).not_nil!
    result.registrations.map { |entry| {entry.name, entry.name_resolved} }.should eq([
      {"echo", true}, {"write", true}, {"add", true}, {"read", true},
      {"Unread.ONE", false}, {"Unread.TWO", false}, {"makeName()", false}, {"`tool-${suffix}`", false},
      {"Unread.THREE", false}, {"add", true},
    ])
  end

  it "requires receiver evidence for short methods while keeping distinctive registration calls" do
    source = <<-TS
      import { McpServer as SDKServer } from "@modelcontextprotocol/server";
      import * as sdk from "@modelcontextprotocol/sdk/server/index.js";
      import { Server } from "other-library";
      const server = new SDKServer();
      let legacy: sdk.Server;
      const unrelated = new Server();
      function install(context: SDKServer, llm: Llm) {
        context.tool("parameter", () => {});
        legacy.resource("typed-variable", "test://uri", () => {});
        server.prompt("bound", () => {});
        window.prompt("browser", fallback);
        llm.prompt("llm", options);
        unrelated.tool("foreign-server", fn);
        llm.registerTool("distinctive", {}, fn);
      }
      class Service {
        typed!: SDKServer;
        constructor(seed: SDKServer, private readonly injected: SDKServer) {
          this.assigned = seed;
        }
        install() {
          this.typed.tool("typed-property", fn);
          this.assigned.tool("assigned-property", fn);
          this.injected.tool("parameter-property", fn);
          this.other.tool("unknown-property", fn);
        }
      }
      TS
    result = Noir::TreeSitterMcpExtractor.extract(source, in_package: true).not_nil!
    result.registrations.map(&.name).should eq([
      "parameter", "typed-variable", "bound", "distinctive", "typed-property", "assigned-property", "parameter-property",
    ])
  end

  it "accepts an untyped JavaScript parameter only with an SDK import and an inline handler" do
    source = <<-JS
      const sdk = require("@modelcontextprotocol/sdk/server/mcp.js");
      function install(server) {
        server.tool("inline", () => {});
        server.tool("reference", fn);
        window.prompt("browser", () => {});
      }
      JS
    Noir::TreeSitterMcpExtractor.extract(source, "script.cjs").not_nil!.registrations.map(&.name).should eq(["inline"])
    Noir::TreeSitterMcpExtractor.extract(source, "script.ts").not_nil!.registrations.should be_empty
    Noir::TreeSitterMcpExtractor.extract(source.lines.skip(1).join("\n"), "script.js", in_package: true)
      .not_nil!.registrations.should be_empty
  end

  it "does not read through nearer destructured, default, rest, loop, or catch bindings" do
    source = <<-JS
      const name = "outer";
      const server = new McpServer();
      function object(tool) { const { name } = tool; server.tool(name, cb); }
      function array(names) { const [{ renamed: name = "default" }] = names; server.tool(name, cb); }
      function defaulted(name = "inner") { server.tool(name, cb); }
      function rest(...name) { server.tool(name, cb); }
      for (const [name] of entries) { server.tool(name, cb); }
      try {} catch ({ name }) { server.tool(name, cb); }
      server.tool(name, cb);
      JS
    result = Noir::TreeSitterMcpExtractor.extract(source, "script.js", in_package: true).not_nil!
    result.registrations.map { |entry| {entry.name, entry.name_resolved} }
      .should eq(Array.new(6, {"name", false}) + [{"outer", true}])
  end

  it "reads JSON Schema properties with a computed or spread type" do
    source = <<-TS
      const base = { type: SchemaType.OBJECT };
      const tools = [
        { name: "computed", inputSchema: { type: SchemaType.OBJECT, properties: { city: {} }, required: ["city"] } },
        { name: "spread", inputSchema: { ...base, properties: { zip: {} } } },
      ];
      server.registerTool("raw", { inputSchema: { properties: z.string(), more: z.number() } }, cb);
      TS
    result = Noir::TreeSitterMcpExtractor.extract(source, in_package: true).not_nil!
    result.registrations.map { |entry| {entry.name, entry.params} }
      .should eq([{"computed", ["city"]}, {"spread", ["zip"]}, {"raw", ["properties", "more"]}])
  end

  it "combines extended, merged, and intersected keys and applies literal masks" do
    source = <<-TS
      const shape = { b: z.number() };
      const merged = z.object({ c: z.string(), a: z.number() });
      const base = z.object({ a: z.string() });
      const both = base.extend(shape).merge(merged).and(z.object({ d: z.number() }));
      server.registerTool("combined", { inputSchema: both }, cb);
      server.registerTool("selected", { inputSchema: both.pick({ b: true, d: true }).omit({ b: true }) }, cb);
      server.registerTool("unread-mask", { inputSchema: base.pick(getFields()).omit({ ...unknown }) }, cb);
      TS
    result = Noir::TreeSitterMcpExtractor.extract(source, in_package: true).not_nil!
    result.registrations.map { |entry| {entry.name, entry.params} }
      .should eq([{"combined", ["a", "b", "c", "d"]}, {"selected", ["d"]}, {"unread-mask", ["a"]}])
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
