// A route chain on the helper's router parameter, path from its parameter.
function resource(app, base, ctl) {
  app.route(base).get(ctl.list).post(ctl.create);
  app.route(`${base}/:id`).get(ctl.show).put(ctl.update).delete(ctl.remove);
}

module.exports = { resource };
