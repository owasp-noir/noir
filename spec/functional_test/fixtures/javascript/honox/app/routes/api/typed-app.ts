import { Hono } from "hono";

const app: Hono = new Hono();
app.get("/typed", (c) => c.json({}));

export { app as default };
