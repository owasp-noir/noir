module.exports = {
  name: 'audit',
  multiple: true,
  register: async (server) => {
    server.route({ method: 'GET', path: '/audit', handler: () => 'audit' });
  }
};
