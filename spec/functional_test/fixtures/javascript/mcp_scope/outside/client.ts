import type { Tool } from "@modelcontextprotocol/client";
import { StdioClientTransport } from "@modelcontextprotocol/client/stdio";

export function adaptTool(remote: Tool) {
  return { name: remote.name, inputSchema: remote.inputSchema };
}
