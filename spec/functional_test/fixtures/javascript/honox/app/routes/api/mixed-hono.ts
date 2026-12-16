import { Hono } from "hono";
import { createRoute } from "honox/factory";

const helper = new Hono();
helper.get("/internal", (c) => c.json({}));

export const POST = createRoute((c) => c.json({ created: true }, 201));
export default createRoute((c) => c.json({ route: true }));
