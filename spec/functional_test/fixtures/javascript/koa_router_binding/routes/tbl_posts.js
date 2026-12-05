import Router from '@koa/router'

const router = new Router()
router.get('/all', (ctx) => { ctx.body = 'posts' })
export default router
