const ApiGateway = require('moleculer-web')

module.exports = {
  name: 'api',
  mixins: [ApiGateway],
  settings: {
    routes: [{ path: '/api', aliases: { 'GET ping': 'api.ping' } }],
  },
  actions: { ping() { return 'pong' } },
}
