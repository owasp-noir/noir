import Fastify from 'fastify';
const app = Fastify();
const handler = async () => ({});
app.get('/first', { schema: { query: { properties: { a: {} } } } }, handler).post('/next', { schema: { body: { properties: { b: {} } } } }, handler);
