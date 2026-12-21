const fastifyPlugin = require('fastify-plugin')
async function aliased (f) {
  f.get('/ali', async () => 'aliased')
}
module.exports = fastifyPlugin(aliased)
