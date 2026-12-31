import { Elysia } from 'elysia'
import mountHealth from './plugins/health'
import { makeCatalog } from './plugins'
import { makeCatalog as makeArchive } from './plugins/archive'
import * as shapes from './plugins/shapes'
import { crud, events, makeAudit, makeMember, makeSearch, makeSettings, makeTheme } from './plugins/shapes'
import { composed } from './plugins/composed'
import { ambiguous } from './plugins/ambiguous'
import { fixed, makeFixed, makeStatus } from './plugins/fixed'

const INTERNAL = '/internal/catalog'
const audit = makeAudit('/audit')
const runtimePrefix = '/run-' + String(40 + 2)

new Elysia()
  .get('/', () => 'root')
  // Imported through a barrel, once per prefix.
  .use(makeCatalog('/v1/catalog'))
  .use(makeCatalog('/v2/catalog'))
  .use(makeCatalog(INTERNAL))
  // Default export, and an alias of a name another module exports too.
  .use(mountHealth('/health'))
  .use(makeArchive('/archive'))
  // Function declarations, in a variable, in a group and in a prefixed instance.
  .use(audit)
  .group('/ops', (app) => app.use(makeAudit('/daily')))
  .use(new Elysia({ prefix: '/outer' }).use(makeAudit('/weekly')))
  // Options objects, defaults, templates and concatenation.
  .use(makeSettings({ prefix: '/settings' }))
  .use(makeSettings())
  .use(makeMember({ prefix: '/member' }))
  .use(crud('users'))
  .use(crud('teams'))
  .use(makeTheme())
  .use(makeTheme('/dark'))
  .use(makeSearch('/search'))
  .use(shapes.makeSearch('/find'))
  .use([events('/events'), await events('/live')])
  .use(composed)
  .use(ambiguous)
  // Already right without following a call.
  .use(makeFixed())
  .use(fixed)
  // Known only at run time.
  .use(makeStatus(runtimePrefix))
  .listen(3000)
