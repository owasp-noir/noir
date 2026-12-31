import { Application, Router } from 'https://deno.land/x/oak/mod.ts';
const app = new Application(); const router = new Router();
router.get('/search', ctx => { ctx.response.body = ctx.request.headers.get('x-\u0069d'); });
app.use(router.routes());
