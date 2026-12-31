import { Elysia } from 'elysia'

export const makeFixed = () => new Elysia({ prefix: '/fixed' }).get('/leaf', () => 'leaf')
export const fixed = new Elysia({ prefix: '/ready' }).get('/leaf', () => 'leaf')
export const makeStatus = (prefix: string) => new Elysia({ prefix }).get('/status', () => 'status')
export const makeUnused = (prefix: string) => new Elysia({ prefix }).get('/unused', () => 'unused')
