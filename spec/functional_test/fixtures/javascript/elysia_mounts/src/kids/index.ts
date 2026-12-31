import { Elysia } from 'elysia'

export const aliased = new Elysia().get('/alias', () => 'ok')
export const spaced = new Elysia().get('/namespace', () => 'ok')
export default new Elysia().get('/default', () => 'ok')
// Mounted nowhere.
export const orphan = new Elysia().get('/orphan', () => 'ok')
export const PATH = '/imported-path'
