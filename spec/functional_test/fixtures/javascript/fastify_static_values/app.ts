import Fastify from 'fastify';
const app = Fastify();
const handler = async () => ({});
const methods = ['GET', 'POST'] as const;
app.route({method: methods, url: '/multi', handler});
const local = ['GET', process.env.VERB] as const;
app.route({method: local, url: '/mixed', handler});
app.route({method: 'GET', url: '/partial/' + process.env.TAIL, handler});
