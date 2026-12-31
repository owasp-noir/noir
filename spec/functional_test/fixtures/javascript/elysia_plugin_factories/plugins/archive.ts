import { Elysia } from 'elysia'

export const makeCatalog = (prefix: string) => new Elysia({ prefix }).get('/old', () => 'old')
