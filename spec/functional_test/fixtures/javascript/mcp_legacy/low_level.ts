import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { ListToolsRequestSchema, type Tool } from "@modelcontextprotocol/sdk/types.js";
import { z } from "zod";

const server = new Server({ name: "low-level", version: "1.0.0" });
const typed: Tool = {
  name: "typed",
  inputSchema: { type: "object", properties: { value: { type: "string" } } },
};

server.setRequestHandler(ListToolsRequestSchema, async () => ({
  tools: [typed, { name: "inline", inputSchema: { type: "object", properties: { number: { type: "number" } } } }],
}));

const tools = [typed];
const inputSchema = z.object({ arg: z.string() }).describe("argument");
tools.push({ name: "pushed", inputSchema });
tools.push({ name: DYNAMIC_NAME, inputSchema: {} });
