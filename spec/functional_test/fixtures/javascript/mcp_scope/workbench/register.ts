import { createApp } from "workspace-fallback";

const promptConfig = { argsSchema: { topic: z.string() } };
const libraryName = "workbench-tool";
function renderPrompt() {}

export default createApp({
  register(context) {
    context.registerTool(libraryName, { inputSchema: { limit: z.number() } }, async () => {});
    context.registerResource("source", "workbench://{item}", {}, async () => {});
    context.registerPrompt("idea", promptConfig, renderPrompt);

    context.tool("legacy-tool", () => {});
    context.resource("legacy-resource", "workbench://ignore", () => {});
    context.prompt("legacy-prompt", () => {});
    context.registerTool("bad-config", "description", () => {});
    context.registerTool("bad-callback", {}, {});
    context.registerResource("bad-uri", {}, {}, () => {});
    context.registerPrompt("bad-arity", {}, () => {}, {});
    context.registerTool({ name: "bad-name" }, {}, () => {});
    const toolDescriptor = { name: "low-level", inputSchema: {} };
  },
});
