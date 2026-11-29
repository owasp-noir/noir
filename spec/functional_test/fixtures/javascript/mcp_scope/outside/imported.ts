import type { McpServer } from "@modelcontextprotocol/server";

export function install(context: McpServer) {
  context.registerTool("type-only", {}, async () => {});
  tool("bare-call", () => {});
  context.tool("bad-callback", {});
  context.tool(["bad-name"], () => {});
}
