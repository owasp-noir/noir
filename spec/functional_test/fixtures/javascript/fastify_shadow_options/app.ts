import Fastify from 'fastify';
const app = Fastify();
const opts = { schema: { query: { properties: { outer: {} } } } };
const handler = async () => ({});
function configure(app, opts) {
  app.get('/dynamic', opts, handler);
}
function addRoutes(app) {
  const opts = { schema: { query: { properties: { inner: {} } } } };
  app.get('/local', opts, handler);
}
app.get('/top', opts, handler);
