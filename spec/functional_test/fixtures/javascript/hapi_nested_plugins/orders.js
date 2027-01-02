module.exports = {
  name: 'orders',
  multiple: true,
  register: async (server) => {
    server.route({ method: 'GET', path: '/orders', handler: () => 'orders' });
    await server.register(require('./lines'));
  }
};
