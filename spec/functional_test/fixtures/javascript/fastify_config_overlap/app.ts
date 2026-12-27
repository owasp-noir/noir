import Fastify from 'fastify';
const app = Fastify();
const handler = async () => ({});
app.get('/normal', handler); app.route({method: 'POST', url: '/configured', schema: {body: {properties: { key: {} }}}, handler});
