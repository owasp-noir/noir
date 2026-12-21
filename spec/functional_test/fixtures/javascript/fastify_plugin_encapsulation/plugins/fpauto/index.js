const fp = require('fastify-plugin')
module.exports = fp(async (f) => { f.get('/ping', async () => 'pong') })
