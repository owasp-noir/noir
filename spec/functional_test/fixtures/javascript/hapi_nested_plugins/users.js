// `health` routes outside the plugin, so the file keeps its bare paths
exports.health = (server) => {
  server.route({ method: 'GET', path: '/health', handler: () => 'ok' });
};
exports.users = {
  name: 'users',
  register: async (server) => {
    server.route({ method: 'GET', path: '/list', handler: () => 'l' });
  }
};
