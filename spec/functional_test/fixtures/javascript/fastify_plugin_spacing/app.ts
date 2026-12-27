import Fastify from 'fastify';
import routes from './routes.js';
const app = Fastify();
app . register /* mount */ (routes, { prefix: '/api' });
const example = "app.register(routes, { prefix: '/example' })";
