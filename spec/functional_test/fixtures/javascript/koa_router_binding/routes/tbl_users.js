import Router from '@koa/router'

const router = new Router()
router.get('/all', (ctx) => { ctx.body = 'users' })
export default router
