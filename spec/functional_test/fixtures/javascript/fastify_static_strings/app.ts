import Fastify from 'fastify';
const app = Fastify();
app.route({ method: 'P\x4fST', url: '/\u0069tems', handler(req, reply) { return req.body['\qtitle']; } });
