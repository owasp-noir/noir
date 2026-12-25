const fastify = require('fastify')();
const path = require('node:path');
fastify.register(require('@fastify/static'), {
  root: path.join(__dirname, 'public'),
  prefix: '/assets/'
});
fastify.register(require('./other'), { root: 'private', prefix: '/unrelated/' });
fastify.register(require('@fastify/static'), { prefix: '/docs/', root: 'docs' });
fastify.get('/live', async () => 'ok');
