import { Router } from "@oak/oak"

const router = new Router()
router.post('/audit', (ctx) => { ctx.response.status = 204 })
export default router
