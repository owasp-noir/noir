import { Hono } from 'hono';
const app = new Hono();
app.get('/search', c => c.req . query('term'));
