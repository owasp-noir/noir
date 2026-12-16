import type { VercelRequest } from "@vercel/node";

const handleGet = (req: VercelRequest) => req.query.search;
export { handleGet as GET };
