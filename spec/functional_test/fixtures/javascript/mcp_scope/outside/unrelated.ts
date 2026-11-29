import { game } from "example-game";
const comment = "import type { McpServer } from '@modelcontextprotocol/server';";
// import type { McpServer } from "@modelcontextprotocol/server";
game.tool("hammer", () => {});
game.resource("wood", "game://wood", () => {});
game.prompt("play", () => {});
game.registerTool("unrelated-modern", {}, () => {});
const unrelated = { name: "screen", inputSchema: { width: 640 } };
