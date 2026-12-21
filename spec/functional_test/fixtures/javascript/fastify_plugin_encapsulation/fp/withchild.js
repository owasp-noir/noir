const fp = require('fastify-plugin')
module.exports = fp(async function (f) {
  f.register(async (c) => {
    c.get('/deep', async () => 'deep')
  }, { prefix: '/inner' })
})
