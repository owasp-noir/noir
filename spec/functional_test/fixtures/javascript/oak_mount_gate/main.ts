import { Router } from "@oak/oak"
import items from "./routes/items.ts"
import audit from "./routes/audit.ts"

const router = new Router()
router.use ('/api', items)
router.use ('/admin', audit.routes ())
export default router
