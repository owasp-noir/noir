import { Elysia } from 'elysia';
new Elysia({ prefix: '/v\x31' }).get('/\u0069tems', ({ query }) => query['\qterm']);
