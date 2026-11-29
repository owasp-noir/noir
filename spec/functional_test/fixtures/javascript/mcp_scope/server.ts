import { McpServer } from "@modelcontextprotocol/server";

const first = new McpServer({ name: "first" });
const second = new McpServer({ name: "second" });
first.registerTool("ambiguous-file", {}, async () => {});

const event = { name: eventType.name, inputSchema: {}, payloadSchema: {} };
