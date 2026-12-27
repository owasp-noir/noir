import { pub } from './base';
import { z } from 'zod';

const config = { method: 'GET', path: '/items/{id}' };
export const read = pub.route (config).input(z.object({ id: z.string(), q: z.string() }));
const hapi = { handler: () => null };
server.route ({ ...hapi, method: 'GET', path: '/hapi-decoy' });
export const create = pub.route ({ path: '/items' }).input(
  z.intersection(z.object({ name: z.string() }), z.object({ enabled: z.boolean() })),
);

const nested = pub.prefix('/items').router({
  search: pub.route({ method: 'GET', path: '/search' }).input(z.object({ term: z.string() })),
});
export const api = pub.prefix('/v2').router({ ...nested });
const other = { method: 'GET', path: '/not-orpc', handler(req, h) { return h.response('OK'); } };
server.route(other);
