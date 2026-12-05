import Router from '@koa/router'

export const usersRouter = new Router()
usersRouter.get('/me', (ctx) => { ctx.body = 'me' })
