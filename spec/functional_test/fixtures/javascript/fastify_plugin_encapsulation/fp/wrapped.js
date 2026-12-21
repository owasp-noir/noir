module.exports = require('fastify-plugin')(async (f) => { f.get('/x', async () => 'x') }, '5.x')
