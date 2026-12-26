import type { FastifyPluginAsync } from "fastify";

declare const overrides: Record<string, unknown>;

export const routes: FastifyPluginAsync = async (app) => {
  app.get("/items", async () => []);
  app.route({
    method: ["POST", "PATCH"],
    url: "/items",
    handler: async (_req, reply) =>
      reply.code(405).header("Allow", "GET").send({ error: "Method not allowed" }),
  });
  app.route({
    method: "PUT",
    url: "/conditional",
    handler: async (req, reply) => req.body
      ? reply.send(req.body)
      : reply.code(405).header("Allow", "GET").send(),
  });
  app.route({
    method: "POST",
    url: "/other",
    handler: async (_req, reply) => log.code(405).header("Allow", "GET").send(),
  });
  app.route({
    method: "DELETE",
    url: "/dynamic",
    handler: async (_req, reply) => reply.code(status).header("Allow", "GET").send(),
  });
  app.route({
    method: "GET",
    url: "/socket",
    handler: async (_req, reply) => reply.code(405).header("Allow", "POST").send(),
    wsHandler: (socket) => socket.close(),
  });
  app.route({
    method: "POST",
    url: "/override",
    handler: async (_req, reply) => reply.code(405).header("Allow", "GET").send(),
    ...overrides,
  });
};
