const shared = require('./shared');
const PARTNER = '/partner';

module.exports = {
  name: 'api',
  register: async (server) => {
    server.route({ method: 'GET', path: '/version', handler: () => 'v' });
    await server.register(require('./orders'));
    await server.register([shared, { plugin: require('./reports'), routes: { prefix: '/reports' } }]);
    await server.register({ plugin: require('./audit'), options: {} }, { routes: { prefix: PARTNER } });
  }
};
