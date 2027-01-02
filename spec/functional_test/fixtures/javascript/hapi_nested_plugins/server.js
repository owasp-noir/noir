const Hapi = require('@hapi/hapi');
const { staff } = require('./staff');
const { health, users } = require('./users');
const shared = require('./shared');
const container = require('./container');

container.register(require('./api'), { lifetime: 'singleton' });

const init = async () => {
  const server = Hapi.server({ port: 3000 });
  await server.register(require('./api'), { routes: { prefix: '/api' } });
  await server.register(staff, { routes: { prefix: '/staff' } });
  await server.register(shared);
  await server.register(require('./pair').left, { routes: { prefix: '/left' } });
  health(server);
  await server.register(users, { routes: { prefix: '/users' } });
  await server.register({ plugin: require('./options'), options: { ...process.env, routes: ['x'] } }, { routes: { prefix: '/opts' } });
  await server.start();
};
init();
