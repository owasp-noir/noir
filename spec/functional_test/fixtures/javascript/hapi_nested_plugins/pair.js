const child = require('./pair_child');

exports.left = { name: 'left', register: async (server) => { await server.register(child); } };
exports.right = { name: 'right', register: async (server) => {} };
