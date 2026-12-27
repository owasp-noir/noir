import { Hono } from 'hono';
import { getCookie } from 'hono/cookie';
import { validator } from 'hono/validator';

const app = new Hono();
app.get('/js-request-hardening/hono/search', c => {
  const q = c?.req?.query();
  const h = c['req'].header?.();
  return c.json([q.page, h['x-id'], c.req.queries().tag]);
});
app.post('/js-request-hardening/hono/submit', validator('json', value => value), c => {
  const { name } = c.req.valid('json');
  return c.json({ name });
});
app.get('/js-request-hardening/hono/session', c => c.text(getCookie?.(c, 'session') || ''));
export default app;
