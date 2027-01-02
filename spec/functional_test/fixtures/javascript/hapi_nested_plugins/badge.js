module.exports = {
  name: 'badge',
  multiple: true,
  register: async (server) => {
    server.route({ method: 'GET', path: '/badge', handler: () => 'badge' });
  }
};
