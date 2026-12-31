import { Elysia } from 'elysia'

export const probes = () => new Elysia().get('/alive', () => 'alive').get('/ready', () => 'ready')
export const makeNotes = (prefix: string) => new Elysia({ prefix }).get('/recent', () => 'recent')
