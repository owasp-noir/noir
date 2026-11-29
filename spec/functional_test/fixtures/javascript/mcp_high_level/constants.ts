import { z } from "zod";

const SearchName = "search";
export { SearchName as toolName };

export const searchSchema = z.object({ query: z.string() });
export const promptArgs = { language: z.string() };

export async function handleSearch() {
  return searchIndex();
}
