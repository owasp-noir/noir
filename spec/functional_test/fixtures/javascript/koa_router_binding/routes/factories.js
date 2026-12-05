import Router from '@koa/router'

export function makeFac() {
  const router = new Router({ prefix: '/fac' })
  router.get('/status', (ctx) => { ctx.body = 'fac' })
  return router
}

export function makePlain() {
  const router = new Router()
  router.get('/hello', (ctx) => { ctx.body = 'hello' })
  return router
}
