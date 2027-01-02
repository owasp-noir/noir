module.exports = {
  name: 'options',
  multiple: true,
  register: async (server) => {
    server.route({ method: 'GET', path: '/options', handler: () => 'options' });
  }
};
