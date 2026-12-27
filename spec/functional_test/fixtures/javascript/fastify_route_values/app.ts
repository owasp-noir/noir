import Fastify from 'fastify';
const app = Fastify();
const method = 'GET';
const prefix = '/books';
const url = prefix + '/:id';
const read = method;
const patch = 'PATCH' as const;
const handler = async (req, reply) => reply.send(req.query.term);

app.route({ method, url, handler });
app.route({ method: read, url: '/authors', handler });
app.route({ method: ['GET', patch], path: '/edit', handler });
app.route({ method: 'POST', url: '/new' + '/title', handler });
app.route({ method: 'PUT', url: `${prefix}/save`, handler });
app.route({ method: 'GET', url: '/incomplete/' + process.env.NAME, handler });
app.route({ method: 'GET', url: '/props', handler: (req, reply) => reply.send([req.body.real, req.query.sort, req.headers['x-tag']]) });
app.route({ method: 'GET', url: '/literal', handler: (req, reply) => reply.send('req.query.fake') });

function scoped(prefix: string) {
  app.route({ method: 'GET', url: prefix, handler });
}
