module.exports = async function (fastify, opts) {
  fastify.get('/:id', async (request) => ({ id: request.params.id }));
  fastify.head('/', async () => ({}));
  fastify.get('/', async () => []);
  fastify.get('/recent/', async () => []);
  fastify.put('/', { prefixTrailingSlash: 'no-slash' }, async () => ({}));
  fastify.patch('/', { prefixTrailingSlash: 'slash' }, async () => ({}));
  fastify.route({ method: 'DELETE', url: '/', prefixTrailingSlash: 'no-slash', handler: async () => ({}) });
  fastify.route({
    method: 'POST',
    url: '/',
    handler: async (request) => request.body,
  });
};
