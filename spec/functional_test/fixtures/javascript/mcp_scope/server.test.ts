import { McpServer } from "@modelcontextprotocol/server";

const server = new McpServer({ name: "test-server" });
server.registerTool("test-tool", {}, async () => {});
