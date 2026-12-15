const ApiGateway = require('moleculer-web')

module.exports = {
  name: 'other',
  mixins: [ApiGateway],
  settings: {
    routes: [{ path: '/other', aliases: { 'GET leaked': 'other.leaked' } }],
  },
  actions: { leaked() { return 'unserved' } },
}
