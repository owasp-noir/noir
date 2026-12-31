import { Elysia } from 'elysia'
import { makeNotes, probes } from './plugins/probes'

const notes = makeNotes('/notes')
const unused = makeNotes('/unused')
const wrap = (plugin: Elysia) => new Elysia({ prefix: '/wrap' }).use(plugin)

// Nothing here calls it: `main.ts` does, and doesn't import elysia.
export const createApp = () =>
  new Elysia()
    // By name and by call.
    .use(probes)
    .group('/internal', (app) => app.use(probes()))
    // One instance in two places, and one whose place isn't followed.
    .group('/team', (app) => app.use(notes))
    .use(new Elysia({ prefix: '/user' }).use(notes))
    .use(wrap(makeNotes('/wrapped')))
