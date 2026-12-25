module.exports = async function (fastify) {
  fastify.get('/', async () => 'root');
  fastify.get('/health', async () => 'ok');
};
