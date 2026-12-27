import { Hono } from 'hono';
import children from './children.js';
const app = new Hono();
app . route /* API */ (
  '/api', children
);
export default app;
