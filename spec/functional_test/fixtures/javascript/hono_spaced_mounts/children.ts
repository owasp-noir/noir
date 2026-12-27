import { Hono } from 'hono';
const children = new Hono();
children.get('/list', c => c.text('hello'));
export default children;
