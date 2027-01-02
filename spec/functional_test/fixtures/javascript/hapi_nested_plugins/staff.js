exports.staff = {
  name: 'staff',
  register: async (server) => {
    server.route({ method: 'GET', path: '/people', handler: () => 'p' });
    await server.register(require('./badge'));
  }
};
