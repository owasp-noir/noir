const Hapi = require('@hapi/hapi');
const { pages } = require('./pages');
const { skipped } = require('./skipped');

const server = Hapi.server({ port: 3000 });
const BASE = '/base';

const handlers = { '/status': (request) => request.query.verbose || 'status', '/version': () => 'version' };
for (const [path, handler] of Object.entries(handlers)) {
  server.route({ method: 'GET', path, handler });
}

const resources = [{ path: '/brands', method: 'GET' }, { path: '/colors', method: ['PUT', 'PATCH'] }];
resources.forEach((r) => {
  server.route({ method: r.method, path: r.path, handler: () => r.path });
});

for (const page of pages) server.route(page);

const left = () => {
  const routes = [{ method: 'GET', path: '/left', handler: () => 'left' }];
  routes.forEach((route) => server.route(route));
};
const right = () => {
  const routes = [{ method: 'GET', path: '/right', handler: () => 'right' }];
  routes.forEach((route) => server.route({ ...route, options: {} }));
};
left();
right();

for (const version of ['v1', 'v2']) {
  for (const [name, verb] of [['cars', 'GET'], ['vans', 'POST']]) {
    const path = `${BASE}/${version}/` + name;
    server.route({ method: verb, path, handler: () => path });
  }
}

skipped(server);
server.start();
