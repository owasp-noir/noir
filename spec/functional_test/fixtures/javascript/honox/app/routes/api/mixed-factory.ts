import { createApp, createRoute } from "honox/factory";

const helper = createApp();
helper.get("/internal", (c) => c.json({}));

export default createRoute((c) => c.json({ route: true }));
