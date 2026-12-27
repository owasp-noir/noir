import Fastify from 'fastify';
const app = Fastify();
const handler = async req => req.query.unrelated;
function init(app, handler) {
  app.route({method: 'GET', url: '/param', handler});
}
function nested(app) {
  const handler = async req => req.body.inside;
  app.route({method: 'POST', url: '/nested', handler});
}
app.route({method: 'GET', url: '/top', handler});
