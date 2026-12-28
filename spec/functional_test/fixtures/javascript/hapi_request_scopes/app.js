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
  { method: 'GET', path: '/js-request-hardening/hapi/replace', handler(req) {
    let fields = req.query;
    if (fields.preview) fields = req.headers;
    else { fields = { ...req.headers }; }
    return fields['x-format'];
  } },
  { method: 'GET', path: '/js-request-hardening/hapi/guard', handler(req) {
    let fields;
    if (req.query.skip) return null;
    else fields = req.state;
    return fields.sid;
  } },
  { method: 'GET', path: '/js-request-hardening/hapi/sources', handler(req) {
    let fields = req.query;
    if (req.query.useHeaders) fields = req.headers;
    return fields.locale;
  } },
  { method: 'GET', path: '/js-request-hardening/hapi/literal', handler(req) {
    if (false) return req.query.disabled;
    const fields = true ? req.state : req.headers;
    return fields.theme;
  } },
  { method: 'GET', path: '/js-request-hardening/hapi/paired', handler(req) {
    const preview = req.query.preview;
    let fields;
    if (preview) fields = req.headers;
    if (!preview) fields = req.state;
    return fields.theme;
  } },
  { method: 'GET', path: '/js-request-hardening/hapi/narrow', handler(req) {
    const compact = req.query.compact;
    let fields = req.query;
    if (compact) fields = req.headers;
    if (compact) return fields['x-limit'];
    return fields.page;
  } },
]);
