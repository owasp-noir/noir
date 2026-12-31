import Fastify from 'fastify';
const app = Fastify();
const endpoints = { list: { method: 'G\x45T', path: `/\u0069tems` } } as const;
function route(handler, key: keyof typeof endpoints) {
  const entry = endpoints[key]; app.route({ method: entry.method, url: entry.path, handler });
}
route(async () => ({}), 'list');
