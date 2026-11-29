import { McpServer, ResourceTemplate } from "@modelcontextprotocol/sdk/server/mcp.js";
import * as child_process from "node:child_process";
import { z } from "zod";
import { registerHelpers } from "./helpers.js";

const info = { name: "Demo Server", version: "1.0.0" };
const server = new McpServer(info);
const notify = z.boolean();
const definitions = { message: z.string(), "retry-count": z.number(), notify };
const StatusUri = "status://system";

server.registerTool("run", { inputSchema: definitions }, async () => {
  child_process.exec("printf fixture");
});
server.registerTool(`strict`, {
  inputSchema: z.strictObject({ item: z.string() }).strict().describe("items"),
}, async () => {});
server.registerTool("wrapped", {
  inputSchema: z.preprocess(normalize, z.object({ raw: z.string() })),
}, async () => {});
server.registerTool("json-schema", {
  inputSchema: { type: "object", properties: { count: { type: "integer" } } },
}, async () => {});
server.registerTool(getName(), { inputSchema: getSchema() }, async () => {});

server.registerResource("info", "info://system", {}, async () => {});
server.registerResource("metrics", `metrics://{period}`, {}, async () => {});
server.registerResource("status", StatusUri, {}, async () => {});
server.registerResource("files", new ResourceTemplate("file:///{path*}{?format}", { list: undefined }), {}, async () => {});
server.registerResource("unread-uri", getUri(), {}, async () => {});

server.registerPrompt("describe", { argsSchema: z.object({ topic: z.string() }) }, async () => {});

registerHelpers(server);

import * as namespace from "./constants.js";
server.tool("namespace", namespace.searchSchema, namespace.handleSearch);
const loaded = await import("./constants.js");
server.tool("awaited", loaded.searchSchema, loaded.handleSearch);

server.registerTool(ToolName.ECHO, { inputSchema: { message: z.string() } }, async () => {});
server.registerTool(ToolName.ADD, { inputSchema: { a: z.number(), b: z.number() } }, async () => {});
server.registerTool({}, {}, async () => {});

class Agent {}
const agent = new Agent();
window.prompt("Enter value", fallback);
llm.prompt("Summarize this", options);
agent.tool("agent-tool", fn);
