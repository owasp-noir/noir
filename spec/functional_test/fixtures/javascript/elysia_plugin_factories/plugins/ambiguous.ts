import { Elysia } from 'elysia'

// Two definitions of one name: neither is picked for the call.
var twice = (prefix: string) => new Elysia({ prefix }).get('/first', () => 'first')
var twice = (prefix: string) => new Elysia({ prefix: `/second${prefix}` }).get('/second', () => 'second')

// The parameter no longer holds the argument.
const makeRewritten = (path: string) => {
  path = path.toLowerCase()
  return new Elysia({ prefix: path }).get('/rewritten', () => 'rewritten')
}

// Several prefixes are possible.
const makeChosen = (prefix: string) => new Elysia({ prefix }).get('/chosen', () => 'chosen')
const makeSpread = (options: { prefix: string }) => new Elysia({ ...options }).get('/spread', () => 'spread')

// One call can be told and the other can't.
const makePartly = (prefix: string) => new Elysia({ prefix }).get('/partly', () => 'partly')

class Plugins {
  static create(prefix: string) {
    return new Elysia({ prefix }).get('/static', () => 'static')
  }
}

export const ambiguous = new Elysia()
  .use(twice('/twice'))
  .use(makeRewritten('/Rewritten'))
  .use(makeChosen(process.env.STAGE ? '/stage' : '/production'))
  .use(makeSpread({ prefix: '/spread' }))
  .use(makePartly(process.env.PARTLY as string))
  .use(makePartly('/known'))
  .use(Plugins.create('/created'))
