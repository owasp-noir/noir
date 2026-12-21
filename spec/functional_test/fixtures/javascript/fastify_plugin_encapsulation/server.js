'use strict'
const path = require('node:path')
const fastify = require('fastify')()
const autoLoad = require('@fastify/autoload')
const fp = require('fastify-plugin')

// routeParams: `_id` and `__a-__b` folders are path params.
fastify.register(autoLoad, {
  dir: path.join(__dirname, 'plugins'),
  options: { prefix: '/api' },
  routeParams: true
})
// No routeParams: the `_lit` folder stays literal.
fastify.register(autoLoad, {
  dir: path.join(__dirname, 'plugins2'),
  options: { prefix: '/v2' }
})

// fastify-plugin wraps ignore the register prefix.
fastify.register(require('./fp/wrapped'), { prefix: '/fpapi' })
const aliased = require('./fp/aliased')
fastify.register(aliased, { prefix: '/fpa' })
fastify.register(require('./fp/manual'), { prefix: '/fpm' })
fastify.register(require('./fp/withchild'), { prefix: '/fpw' })
fastify.register(async (par) => {
  par.register(require('./fp/kid'), { prefix: '/ignored' })
}, { prefix: '/par' })
fastify.register(fp(async (f) => {
  f.get('/inl', async () => 'inline')
}), { prefix: '/fpi' })
const localFp = fp(async (f) => {
  f.get('/loc', async () => 'local')
})
fastify.register(localFp, { prefix: '/fpl' })

// These keep their prefix: encapsulated, a plain plugin, unread options.
fastify.register(require('./fp/enc'), { prefix: '/fpe' })
fastify.register(require('./fp/plain'), { prefix: '/plain' })
fastify.register(require('./fp/dynamic'), { prefix: '/dyn' })

fastify.listen({ port: 3000 })
