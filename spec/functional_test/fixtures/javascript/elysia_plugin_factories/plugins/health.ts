import { Elysia } from 'elysia'

export default (prefix: string) => new Elysia({ prefix }).get('/live', () => 'live')
