import { Client } from "@modelcontextprotocol/client";

const client = new Client({ name: "consumer" });
client.callTool({ name: "client-tool", arguments: {} });
client.listTools();
client.readResource({ uri: "notes://test" });
