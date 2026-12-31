import { Elysia } from 'elysia'

// Two locals of one name.
export function firstApp() {
    const sub = new Elysia().get('/one', () => 'ok')
    return new Elysia().mount('/first', sub.fetch)
}
export function secondApp() {
    const sub = new Elysia().get('/two', () => 'ok')
    const app = new Elysia()
    app.mount('/second', sub.fetch)
    return app
}
// The target is what a call returns.
const makeSub = () => new Elysia().get('/made', () => 'ok')
export const viaFactory = new Elysia().mount('/factory', makeSub().fetch)
