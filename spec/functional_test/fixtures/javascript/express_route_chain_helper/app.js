const express = require('express');

const app = express();

const ok = (req, res) => res.send('ok');
const booksCtl = { list: ok, create: ok, show: ok, update: ok, remove: ok };
const authorsCtl = { list: ok, create: ok, show: ok, update: ok, remove: ok };
const postsCtl = { count: ok, tags: ok, addTag: ok };
const legacyCtl = { list: ok, show: ok };

// A route chain on the helper's router parameter, path from its parameter.
function resource(app, base, ctl) {
  app.route(base).get(ctl.list).post(ctl.create);
  app.route(`${base}/:id`).get(ctl.show).put(ctl.update).delete(ctl.remove);
}

// Same parameter names, a template with a prefix and a suffix, and a
// literal route chain that does not depend on the call site.
function archive(app, base, ctl) {
  app.route(`/archive${base}/export`)
    .get(ctl.list)
    .post(ctl.create);
  app.route('/archive/health').get(ok);
}

// A route chain next to a plain verb call.
function nested(app, base, ctl) {
  app.get(`${base}/count`, ctl.count);
  app.route(`${base}/:postId/tags`).get(ctl.tags).post(ctl.addTag);
}

// The inner arrow rebinds `base`: not the helper's argument.
function aliases(app, base, handler) {
  ['/a', '/b'].forEach((base) => {
    app.route(base).get(handler);
  });
}

// A literal registration on the chain's line is its own route.
const both = (app, base, h) => { app.route(base).get(h); app.get('/health', h); };

// A reassigned router or path parameter leaves the chain to the parser.
function reassignRouter(app, base, h) {
  app = express.Router();
  app.route(base).get(h);
  app.route(`${base}/z`).get(h);
}
function reassignBase(app, base, h) {
  base = '/v2' + base;
  app.route(base).get(h);
}

function optionalReceiver(app, base, h) {
  app?.route(`${base}/optional-receiver`).get(h);
}

// `.all()` is not forwarded; a non-Route link leaves the chain to the parser.
function odd(app, base, h) {
  app.route(base).all(h).get(h).post(h);
  app.route(`${base}/odd`).get(h).foo(h).put(h);
  app.route(`${base}/opt`)?.get(h);
}

// The verb-call helper idiom.
function legacy(app, base, ctl) {
  app.get(base, ctl.list);
  app.get(`${base}/:legacyId`, ctl.show);
}

resource(app, '/books', booksCtl);
resource(app, '/authors', authorsCtl);
// A path the call site does not spell out: not reported.
resource(app, process.argv.includes('--x') ? '/x' : '/dyn', authorsCtl);
archive(app, '/books', booksCtl);
nested(app, '/posts', postsCtl);
aliases(app, '/zzz', ok);
legacy(app, '/legacy', legacyCtl);
both(app, '/one', ok);
reassignRouter(app, '/rr', ok);
optionalReceiver(app, '/m', ok);
reassignBase(app, '/rb', ok);
odd(app, '/m', ok);

// A router mounted in this file: its prefix is not tracked for helper
// calls, so the chain is not reported at the root.
const shop = express.Router();
resource(shop, '/tags', booksCtl);
app.use('/shop', shop);

// A router this scan never sees mounted: no root routes for it.
const loose = express.Router();
resource(loose, '/loose', booksCtl);

app.route('/status').get(ok).head(ok);

app.use('/api', require('./items'));

app.listen(3000);
