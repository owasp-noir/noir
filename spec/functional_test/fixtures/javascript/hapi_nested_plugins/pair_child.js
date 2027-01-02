module.exports = {
  name: 'pair_child',
  multiple: true,
  register: async (server) => {
    server.route({ method: 'GET', path: '/pair-child', handler: () => 'pair_child' });
  }
};
