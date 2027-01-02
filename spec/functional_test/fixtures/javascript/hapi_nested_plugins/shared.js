module.exports = {
  name: 'shared',
  multiple: true,
  register: async (server) => {
    server.route({ method: 'GET', path: '/shared', handler: () => 'shared' });
  }
};
