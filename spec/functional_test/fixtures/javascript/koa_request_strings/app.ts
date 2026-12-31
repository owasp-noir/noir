import Koa from 'koa';
import Router from '@koa/router';
const app = new Koa(); const router = new Router();
router.get('/search', ctx => { ctx.body = ctx.query['\qterm']; });
app.use(router.routes());
