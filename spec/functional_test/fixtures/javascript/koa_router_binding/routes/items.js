import Router from '@koa/router'

const items = new Router()
items.get('/items/:id', (ctx) => { ctx.body = ctx.params })
export default items
