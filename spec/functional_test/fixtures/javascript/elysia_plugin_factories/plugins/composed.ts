import { Elysia } from 'elysia'
import { REPORTS } from './constants'

const DOCS = '/docs'
const make = (prefix: string) => new Elysia({ prefix }).get('/page', () => 'page')

// A factory that mounts another one.
const inner = (prefix: string) => new Elysia({ prefix }).get('/leaf', () => 'leaf')
const outer = (prefix: string) => new Elysia({ prefix }).use(inner('/inner'))

// Links and statements after the instance is made.
const extended = make('/extended').get('/more', () => 'more')
function makeRouter(prefix: string) {
  const router = new Elysia({ prefix })
  router.get('/statement', () => 'statement')
  router.group('/sub', (app) => app.get('/deep', () => 'deep'))
  return router
}
const reports = new Elysia({ prefix: REPORTS })
reports.get('/monthly', () => 'monthly')

// The parameter is a group prefix, of an instance or of a function plugin.
const makeGroup = (prefix: string) => new Elysia().group(prefix, (app) => app.get('/grouped', () => 'grouped'))
const makePlugin = (prefix: string) => (app: Elysia) => app.group(prefix, (g) => g.get('/curried', () => 'curried'))

// Its own `make`, not the one above.
function wrap() {
  const make = (prefix: string) => new Elysia({ prefix }).get('/shadowed', () => 'shadowed')
  return new Elysia().use(make('/wrapped'))
}

export const composed = new Elysia()
  .use(outer('/nested'))
  .use(extended)
  .use(makeRouter('/router'))
  .use(reports)
  .use(new Elysia({ prefix: DOCS }).get('/intro', () => 'intro'))
  .use(makeGroup('/group'))
  .use(makePlugin('/plugin'))
  .use(wrap())
