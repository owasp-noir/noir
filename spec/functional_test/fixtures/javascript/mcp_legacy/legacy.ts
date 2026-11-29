import { McpServer, ResourceTemplate } from "@modelcontextprotocol/server";
import { z } from "zod";

class Service {
  server = new McpServer({ name: "legacy", version: "1.0.0" });

  install() {
    const callback = async () => {};
    const annotations = { readOnlyHint: true, title: "Read only" };
    const shape = { filename: z.string() };

    this.server.tool("callback-only", callback);
    this.server.tool("described", "Description", callback);
    this.server.tool("with-shape", shape, callback);
    this.server.tool("described-shape", "Description", { value: z.string() }, callback);
    this.server.tool("shape-hints", shape, annotations, callback);
    this.server.tool("described-shape-hints", "Description", shape, annotations, callback);
    this.server.tool("only-hints", annotations, callback);

    this.server.resource("legacy-fixed", "fixed://catalog", callback);
    this.server.resource("legacy-template", new ResourceTemplate("legacy://{id}", {}), { mimeType: "text/plain" }, callback);
    this.server.prompt("plain", callback);
    this.server.prompt("described", "Description", callback);
    this.server.prompt("shaped", shape, callback);
    this.server.prompt("described-shape", "Description", shape, callback);
  }
}
