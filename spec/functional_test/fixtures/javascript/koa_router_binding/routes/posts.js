import Router from '@koa/router'

export const postsRouter = new Router()
postsRouter.get('/latest', (ctx) => { ctx.body = 'latest' })
