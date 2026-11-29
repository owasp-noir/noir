import { toolName as importedName, searchSchema, promptArgs, handleSearch } from "./constants.js";

const localName = `local`;

export function registerHelpers(context: any) {
  context.registerTool(importedName, { inputSchema: searchSchema.shape }, handleSearch);
  context.registerTool(localName, { inputSchema: EXTERNAL_SCHEMA }, async () => {});
  context.registerTool(UNKNOWN_TOOL, {}, async () => {});
  context.registerPrompt("find", { argsSchema: promptArgs }, async () => {});
}
