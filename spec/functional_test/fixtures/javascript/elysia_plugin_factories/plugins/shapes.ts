import { Elysia } from 'elysia'

// Two factories with the same parameter name.
export function makeAudit(base: string) {
  return new Elysia({ prefix: base }).get('/log', () => 'log').post('/log', ({ body }) => body)
}
export function events(base: string) {
  return new Elysia({ prefix: base }).get('/stream', () => 'stream')
}

export const makeSettings = ({ prefix = '/preferences' }: { prefix?: string } = {}) =>
  new Elysia({ prefix }).get('/all', () => 'all')
export const makeMember = (opts: { prefix: string }) =>
  new Elysia({ prefix: opts.prefix }).get('/card', () => 'card')

export const crud = (name: string) =>
  new Elysia({ prefix: `/crud/${name}` }).get('/', () => 'index').get(`/${name}-export`, () => 'export')

export const makeTheme = (prefix = '/light') => new Elysia({ prefix }).get('/colors', () => 'colors')
export const makeSearch = (base: string) => new Elysia({ prefix: base + '/by' }).get('/name', () => 'name')
