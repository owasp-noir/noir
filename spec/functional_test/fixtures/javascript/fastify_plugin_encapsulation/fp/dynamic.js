const fp = require('fastify-plugin')
const opts = require('./opts')
module.exports = fp(async function (f) {
  f.get('/unread', async () => 'unread options')
}, opts)
