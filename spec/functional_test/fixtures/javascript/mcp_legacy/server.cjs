const { McpServer } = require("@modelcontextprotocol/sdk/server/mcp.js");
const { name, schema } = require("./exports.cjs");

const server = new McpServer({ name: "commonjs" });
server.registerTool(name, { inputSchema: schema }, async () => {});

const handlers = require("./exports.cjs");
server.tool("external", handlers.schema, handlers.run);
