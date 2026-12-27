const Hapi = require('@hapi/hapi');
const server = Hapi.server();
server.route([
  { method: 'GET', path: '/js-request-hardening/hapi/search', handler(req) {
    const { omitted, ...q } = req.query;
    for (const req of [{ query: { local: true } }]) void req.query.local;
    return [q.page, req.headers['x-id'], req.query.real];
  } },
  { method: 'GET', path: '/js-request-hardening/hapi/numeric', handler(req) {
    const { 2: second } = req.query;
    return [req.query[0], second];
  } },
  { method: 'GET', path: '/js-request-hardening/hapi/scoped', handler(req) {
    let q = req.query;
    { q = { local: 'generated' }; }
    const read = function req() { return req.query.phantom; };
    return [q.local, req.query.real];
  } },
]);
