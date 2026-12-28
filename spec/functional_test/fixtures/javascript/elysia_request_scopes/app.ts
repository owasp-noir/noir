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
  })
  .get('/js-request-hardening/elysia/choose', context => {
    let fields;
    context.headers.mode ? (fields = context.query) : (fields = { ...context.query });
    return fields.page;
  })
  .get('/js-request-hardening/elysia/clear', context => {
    let fields = context.query;
    if (context.headers.mode) fields = { label: 'compact' };
    else fields = { label: 'full' };
    return fields.label;
  })
  .get('/js-request-hardening/elysia/sources', context => {
    const fields = context.query.preview ? context.headers : context.cookie;
    return fields.language;
  })
  .get('/js-request-hardening/elysia/defaults', context => {
    let fields = {};
    if (context.headers.enabled) fields = context.query;
    return fields['page'];
  })
  .get('/js-request-hardening/elysia/paired', context => {
    const custom = context.query.custom;
    let fields = context.cookie;
    if (custom) fields = context['headers'];
    if (!custom) fields = context.query;
    return fields.locale;
  })
  .get('/js-request-hardening/elysia/narrow', context => {
    const mobile = context.query.mobile;
    let fields = context.headers;
    if (!mobile) fields = context.query;
    return mobile ? fields['x-layout'] : fields.layout;
  });
export default app;
