module.exports = {
  name: 'reports',
  multiple: true,
  register: async (server) => {
    server.route({ method: 'GET', path: '/daily', handler: () => 'reports' });
  }
};
