import { Router } from "@oak/oak"

const router = new Router()
router.get('/items', (ctx) => { ctx.response.body = [] })
export default router.routes()
