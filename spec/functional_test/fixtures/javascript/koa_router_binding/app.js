import Koa from 'koa'
import Router from '@koa/router'
import { registerBilling } from './routes/billing.js'
import { registerShared } from './routes/shared.js'
import { registerAdmin } from './routes/admin.js'
import { usersRouter, feedRouter } from './routes/index.js'
import items from './routes/items.js'
import tblUsers from './routes/tbl_users.js'
import tblPosts from './routes/tbl_posts.js'
import { makeFac, makePlain } from './routes/factories.js'

const app = new Koa()
const h = (ctx) => { ctx.body = 'ok' }

// A helper that receives the router registers on it.
const bill = new Router({ prefix: '/bill' })
registerBilling(bill)

// The same helper called with two different routers.
const one = new Router({ prefix: '/one' })
const two = new Router({ prefix: '/two' })
registerShared(one)
registerShared(two)

// Nested helpers: registerAdmin hands its router to registerAudit.
const adm = new Router({ prefix: '/adm' })
registerAdmin(adm)

// Named re-exports, plain and renamed.
const api = new Router({ prefix: '/api' })
api.use('/accounts', usersRouter.routes())
api.use('/feed', feedRouter.routes())

// A pathless mount under a parameterised prefix.
const pv = new Router({ prefix: '/pv/v:version' })
pv.use(items.routes())

// The same shape with both routers in this file.
const pq = new Router({ prefix: '/pq/v:version' })
const things = new Router()
things.get('/things/:id', h)
pq.use(things.routes())

// A helper defined in this file.
function registerLocal(r) {
  r.get('/local', h)
}
registerLocal(bill)

// Routes registered by a loop over a literal table.
const dyn = new Router({ prefix: '/dyn' })
for (const e of [{ method: 'get', path: '/orders' }, { method: 'post', path: '/orders' }]) dyn[e.method](e.path, h)

// Routers mounted by a loop over a literal table.
const tbl = new Router({ prefix: '/tbl' })
for (const [p, child] of [['/users', tblUsers], ['/posts', tblPosts]]) tbl.use(p, child.routes())

const fac = makeFac()
const plain = makePlain()

for (const r of [bill, one, two, adm, api, pv, pq, dyn, tbl, fac, plain]) app.use(r.routes())
app.listen(3000)
