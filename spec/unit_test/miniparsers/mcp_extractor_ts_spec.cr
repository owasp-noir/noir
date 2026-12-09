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

  it "requires function evidence for unknown receivers in JavaScript and TypeScript" do
    source = <<-JS
      const sdk = require("@modelcontextprotocol/sdk/server/mcp.js");
      function install(server) {
        server.tool("inline", () => {});
        server.tool("reference", fn);
        server.tool("known-reference", local);
        window.prompt("browser", () => {});
      }
      function local() {}
      JS
    expected = ["inline", "known-reference"]
    Noir::TreeSitterMcpExtractor.extract(source, "script.cjs").not_nil!.registrations.map(&.name).should eq(expected)
    Noir::TreeSitterMcpExtractor.extract(source, "script.ts").not_nil!.registrations.map(&.name).should eq(expected)
    Noir::TreeSitterMcpExtractor.extract(source.lines.skip(1).join("\n"), "script.js", in_package: true)
      .not_nil!.registrations.map(&.name).should eq(expected)
  end

  it "finds imported servers, factory results, context members, inherited servers and barrel constructors" do
    imports = ->(specifier : String) do
      case specifier
      when "../server.js"
        Noir::TreeSitterMcpExtractor::Import.new(<<-TS, "server.ts")
          import { McpServer } from "@modelcontextprotocol/server";
          export const server = new McpServer();
          export let typedServer: McpServer;
          export function build(): McpServer { return runtimeFactory(); }
          TS
      when "./barrel"
        Noir::TreeSitterMcpExtractor::Import.new(
          %(export { McpServer } from "@modelcontextprotocol/server";), "barrel.ts")
      end
    end
    source = <<-TS
      import { server, typedServer, build } from "../server.js";
      import { McpServer } from "./barrel";
      import { logger } from "other-library";
      import { pending } from "./unavailable";
      const made = createServer();
      const built = build();
      type ProjectServer = McpServer;
      function createServer(): ProjectServer { return new McpServer(); }
      server.tool("imported-server", { q: z.string() }, cb);
      typedServer.tool("imported-typed-server", cb);
      made.tool("local-factory", cb);
      built.tool("imported-factory", cb);
      ctx.server.tool("context-member", () => {});
      pending.prompt("unavailable-project-import", () => {});
      logger.tool("foreign-import", () => {});
      class Mine extends McpServer {
        setup() { this.prompt("inherited-server", cb); }
      }
      class Logger {
        setup() { this.prompt("foreign-this", () => {}); }
      }
      new McpServer().resource("barrel-constructor", "test://uri", cb);
      TS
    result = Noir::TreeSitterMcpExtractor.extract(source, in_package: true, imports: imports).not_nil!
    result.registrations.map(&.name).should eq([
      "imported-server", "imported-typed-server", "local-factory", "imported-factory", "context-member",
      "unavailable-project-import", "inherited-server", "barrel-constructor",
    ])
    result.registrations.first.params.should eq(["q"])
  end

  it "bounds duplicate self-assignments, property cycles and recursive factories" do
    assignments = Array.new(10, "this.a = this.a;").join("\n")
    source = <<-TS
      class Service {
        install() {
          #{assignments}
          this.a.tool("self", () => {});
          this.b.tool("pair", () => {});
          this.ready.tool("ready", cb);
          this.linked.tool("linked", cb);
        }
        first() { this.b = this.c; }
        second() { this.c = this.b; }
        configure() {
          this.ready = this.linked;
          this.linked = this.ready;
          this.ready = new McpServer();
        }
      }
      function make() { return make(); }
      const recursive = make();
      recursive.tool("factory-cycle", () => {});
      TS
    result = Noir::TreeSitterMcpExtractor.extract(source, in_package: true).not_nil!
    result.registrations.map(&.name).should eq(["ready", "linked"])
  end

  it "uses module.exports for a bare require value and preserves namespace import semantics" do
    imports = ->(specifier : String) do
      case specifier
      when "./shape.cjs"
        Noir::TreeSitterMcpExtractor::Import.new("module.exports = { q: z.string() };", "shape.cjs")
      when "./shape.js"
        Noir::TreeSitterMcpExtractor::Import.new("export default { q: z.string() };", "shape.ts")
      end
    end
    source = <<-TS
      import * as shape from "./shape.js";
      const commonjs = require("./shape.cjs");
      const server = new McpServer();
      server.tool("direct", commonjs, cb);
      server.tool("namespace", shape, cb);
      server.tool("default-member", shape.default, cb);
      TS
    result = Noir::TreeSitterMcpExtractor.extract(source, in_package: true, imports: imports).not_nil!
    result.registrations.map { |entry| {entry.name, entry.params} }.should eq([
      {"direct", ["q"]}, {"namespace", [] of String}, {"default-member", ["q"]},
    ])
  end

  it "bounds repeated aliases in a cyclic schema while retaining independent keys" do
    arguments = Array.new(10, "cycle").join(", ")
    source = <<-TS
      const cycle = wrap(#{arguments});
      const composed = cycle.and(z.object({ q: z.string() }));
      server.registerTool("cycle", { inputSchema: cycle }, () => {});
      server.registerTool("composed", { inputSchema: composed }, () => {});
      TS
    result = Noir::TreeSitterMcpExtractor.extract(source, in_package: true).not_nil!
    result.registrations.map(&.params).should eq([[] of String, ["q"]])
  end

  it "reads declarations in switch cases and defaults before the outer scope" do
    source = <<-TS
      const name = "outer";
      switch (kind) {
        case 1:
          const name = "inner";
          server.registerTool(name, {}, cb);
          break;
      }
      switch (kind) {
        default:
          const name = "fallback";
          server.registerTool(name, {}, cb);
      }
      server.registerTool(name, {}, cb);
      TS
    result = Noir::TreeSitterMcpExtractor.extract(source, in_package: true).not_nil!
    result.registrations.map(&.name).should eq(["inner", "fallback", "outer"])
  end

  it "accepts member and subscript names across the older overloads" do
    source = <<-TS
      const server = new McpServer();
      const Names = { ECHO: "echo", DOCS: "docs" } as const;
      server.tool(Names.ECHO, { message: z.string() }, () => {});
      server.resource(Names["DOCS"], "test://uri", () => {});
      server.prompt(Unknown["ASK"], () => {});
      TS
    result = Noir::TreeSitterMcpExtractor.extract(source, in_package: true).not_nil!
    result.registrations.map { |entry| {entry.name, entry.name_resolved, entry.params} }.should eq([
      {"echo", true, ["message"]}, {"docs", true, [] of String}, {"Unknown[\"ASK\"]", false, [] of String},
    ])
  end

  it "keeps a computed name on a known server and requires a readable one elsewhere" do
    source = <<-TS
      const server = new McpServer();
      server.tool(PREFIX + "search", { q: z.string() }, () => {});
      server.prompt(nameFor("ask"), () => {});
      server.tool({ not: "a name" }, () => {});
      ctx.server.tool(PREFIX + "other", () => {});
      TS
    result = Noir::TreeSitterMcpExtractor.extract(source, in_package: true).not_nil!
    result.registrations.map { |entry| {entry.kind, entry.name, entry.name_resolved, entry.params} }.should eq([
      {"tool", "PREFIX + \"search\"", false, ["q"]}, {"prompt", "nameFor(\"ask\")", false, [] of String},
    ])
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

  it "does not use an unrelated Server constructor to name MCP endpoints" do
    source = <<-TS
      import { McpServer } from "@modelcontextprotocol/server";
      import { Server } from "some-other-library";
      const telemetry = new Server({ name: "telemetry" });
      const server = new McpServer();
      server.registerTool("ping", {}, () => {});
      TS

    result = Noir::TreeSitterMcpExtractor.extract(source).not_nil!
    result.server_names.should be_empty
    result.registrations.map(&.name).should eq(["ping"])
  end

  it "does not treat SDK type imports as evidence of a server implementation" do
    source = <<-TS
      import type { Tool } from "@modelcontextprotocol/sdk/types.js";
      const server = { tool(name: string, callback: () => void) {} };
      server.tool("not-mcp", () => {});
      TS

    Noir::TreeSitterMcpExtractor.extract(source).should be_nil
  end
end
