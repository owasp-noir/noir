import { Elysia } from 'elysia'

export const makeCatalog = (prefix: string) =>
  new Elysia({ name: 'catalog', prefix })
    .get('/list', () => 'list')
    .post('/items/:id', ({ body, query }) => [body, query.dry])
