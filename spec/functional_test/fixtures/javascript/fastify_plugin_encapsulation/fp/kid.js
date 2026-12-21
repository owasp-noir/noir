const fp = require('fastify-plugin')
module.exports = fp(async function (f) {
  f.get('/kid', async () => 'kid')
})
