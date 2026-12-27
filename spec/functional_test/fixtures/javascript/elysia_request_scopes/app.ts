import { Elysia } from 'elysia';

const app = new Elysia()
  .get('/js-request-hardening/elysia/search', context => {
    const { omitted, ...q } = context.query;
    const fields = true ? context.query : context.query;
    return [q.page, fields.term];
  })
  .get('/js-request-hardening/elysia/scoped', context => {
    let q = context.query;
    { q = { local: 'generated' }; }
    const read = function context() { return context.query.phantom; };
    return [q.local, context.query.real];
  })
  .get('/js-request-hardening/elysia/headers', async context => {
    const headers = await context.headers;
    return headers['x-id'];
  });
export default app;
