import { Elysia } from 'elysia'

export const legacy = new Elysia()
    .get('/ping', ({ query }) => query.verbose)
    .post('/orders', ({ body }) => body)
