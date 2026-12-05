export function registerShared(router) {
  router.get('/ping', (ctx) => { ctx.body = 'pong' })
}
