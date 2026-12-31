import { Elysia } from 'elysia'

const inner = new Elysia().get('/leaf', () => 'ok')
// Mounted by index.ts and served by server.ts, which never names elysia.
const shared = new Elysia().get('/shared', () => 'ok')
export { inner as behind, shared }
