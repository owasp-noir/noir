import { initContract } from '@ts-rest/core';
import { z } from 'zod';

const c = initContract();
const method = 'GET' as const;
const base = '/api';
const meta = { method, path: base + '/items/:id' };
const fields = { id: z.string(), q: z.string() } as const;
const query = z.object(fields);
const mask = { q: true };
const entries = {
  read: { ...meta, query: query.pick(mask), headers: z.object({ id: z.string() }) },
  create: {
    method: 'POST', path: `${(base as string)}/items`,
    body: z.union([
      z.object({ kind: z.literal('one'), name: z.string() }),
      z.object({ kind: z.literal('two'), count: z.number() }),
    ]),
  },
  update: {
    method: 'PATCH', path: '/items/:id',
    body: z.object({ id: z.string(), name: z.string() }).safeExtend({ enabled: z.boolean() }),
  },
  fake: example({ method: 'GET', path: '/not-a-route' }),
  invalid: { method: 'INVALID', path: '/invalid-method' },
};

export const contract = c.router(entries, { pathPrefix: '/v1' });

export const decoys = c.router({
  fake: example({ method: 'GET', path: '/not-a-route' }),
  invalid: { method: 'INVALID', path: '/invalid-method' },
});

const factoryPath = '/computed';
class ContractFactory {
  [factoryPath]() {
    return c.router({ read: { method: 'GET', path: `${factoryPath}` } });
  }
}
export const factoryContract = new ContractFactory()[factoryPath]();

const include = true as const;
const variants = [
  z.object({ name: z.string() }),
  z.object({ count: z.number() }),
] as const;
const options = { pathPrefix: '/v2' } as const;
const defaults = { body: z.object({ removed: z.string() }) };
const items = c.router({
  create: { ...defaults, method: 'POST', path: '/create', body: z.union(variants) },
  read: { method: 'GET', path: '/stale' },
}, { pathPrefix: '/items' });

export const v2 = c.router({
  ...items,
  read: { method: 'GET', path: '/current', query: query.pick({ q: include }) },
}, options);

const searchOptions = {
  method: 'GET',
  path: '/search',
  query: z.object({ ...query.shape, page: z.number() }).omit({ id: true }),
} as const;
const writeOptions = {
  method: 'POST',
  path: '/write',
  body: z.object({ title: z.string() }).or(z.object({ content: z.string() })),
} as const;
export const extra = c.router({
  search: c.query(searchOptions),
  write: c.mutation(writeOptions),
}, { pathPrefix: '/v3' });
