module.exports = {
  name: 'lines',
  multiple: true,
  register: async (server) => {
    server.route({ method: 'GET', path: '/lines', handler: () => 'lines' });
  }
};
