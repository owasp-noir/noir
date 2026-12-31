import { Elysia } from 'elysia'

const prefixed = new Elysia().get('/leaf', () => 'ok')
const guarded = new Elysia().get('/leaf', () => 'ok')
export const parentPrefix = new Elysia({ prefix: '/parent' }).mount('/child', prefixed.fetch)
export const parentGuard = new Elysia().guard({}, (app) => app.mount('/guard', guarded.fetch))

// Elysia answers 404 for these: it strips the mount path by its length, and
// the prefix around the mount is not in it. No prefix is reported.
const inGroup = new Elysia().get('/in-group', () => 'ok')
const inPlugin = new Elysia().get('/in-plugin', () => 'ok')
const inGuard = new Elysia().get('/in-guard', () => 'ok')
const made = () => new Elysia().mount('/made', new Elysia().get('/in-made', () => 'ok').fetch)
export const parentGroup = new Elysia().group('/group', (app) => app.mount('/lost', inGroup.fetch))
const mounting = new Elysia().mount('/lost', inPlugin.fetch)
export const parentPlugin = new Elysia({ prefix: '/plugins' }).use(mounting).use(made())
export const prefixedGuard = new Elysia({ prefix: '/guarded' }).guard({}, (app) => app.mount('/lost', inGuard.fetch))

// The same when the mounting plugin gets below the prefix on its way through a
// helper, an array or an object.
const inHelper = new Elysia().get('/in-helper', () => 'ok')
const inArray = new Elysia().get('/in-array', () => 'ok')
const inObject = new Elysia().get('/in-object', () => 'ok')
const passed = new Elysia().get('/passed', () => 'ok').mount('/lost', inHelper.fetch)
const versioned = (prefix: string, child: Elysia) => new Elysia({ prefix }).use(child)
const listed = [new Elysia().mount('/lost', inArray.fetch)]
const held = { plugin: new Elysia().mount('/lost', inObject.fetch) }
export const indirect = new Elysia({ prefix: '/indirect' }).use(held.plugin)
for (const plugin of listed) indirect.use(plugin)
export const parentHelper = new Elysia().use(versioned('/v1', passed)).use(versioned('/v2', passed))

// Used by workspace.ts, which names this file by its package.
const inPackage = new Elysia().get('/in-package', () => 'ok')
export const packaged = new Elysia().mount('/lost', inPackage.fetch)

// Used through what a call returns, with more calls after it. The first is below
// a prefix; the other two are served as written and below their mount.
const inFactory = new Elysia().get('/in-factory', () => 'ok')
const onFactory = new Elysia().get('/on-factory', () => 'ok').mount('/lost', inFactory.fetch)
const createApp = (prefix = '') => new Elysia({ prefix })
createApp('/factory').use(onFactory).get('/after-prefix', () => 'ok').listen(3007)
const chained = new Elysia().get('/chained', () => 'ok')
createApp().use(chained).get('/after', () => 'ok').listen(3008)
const invoked = new Elysia().get('/invoked', () => 'ok')
;(() => { new Elysia().use(invoked).listen(3009) })()
new Elysia().mount('/again', chained.fetch).mount('/again-invoked', invoked.fetch).listen(3010)
