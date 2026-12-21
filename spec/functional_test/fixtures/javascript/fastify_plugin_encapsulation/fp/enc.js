const fp = require('fastify-plugin')
module.exports = fp(async function (f) {
  f.get('/enc', async () => 'encapsulated')
}, { encapsulate: true })
