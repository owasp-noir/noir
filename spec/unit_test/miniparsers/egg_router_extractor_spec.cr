require "../../spec_helper"
require "../../../src/miniparsers/egg_router_extractor"

describe Noir::EggRouterExtractor do
  it "reads verbs, named routes, resources, redirects and namespaces" do
    content = <<-JS
      module.exports = app => {
        const { router, controller } = app;
        router.get('/a', controller.a.index);
        router.post('named', '/b', auth, 'b.create');
        app.router.resources('/c/', controller.c);
        router.redirect('/d', '/e', 302);
        const v1 = router.namespace('/v1');
        v1.del('/f/:id', controller.f.destroy,);
        app.get('/g', controller.g.show);
      };
      JS
    routes = Noir::EggRouterExtractor.extract(content)
    routes.map { |r| {r.verb, r.path, r.handler, r.line} }.should eq [
      {"get", "/a", "controller.a.index", 3},
      {"post", "/b", "'b.create'", 4},
      {"resources", "/c/", "controller.c", 5},
      {"redirect", "/d", "302", 6},
      {"del", "/v1/f/:id", "controller.f.destroy", 8},
      {"get", "/g", "controller.g.show", 9},
    ]
  end

  it "keeps a two-argument string handler as the controller, not the path" do
    routes = Noir::EggRouterExtractor.extract(%(router.get('/home', 'home.index');))
    routes.map { |r| {r.path, r.handler} }.should eq [{"/home", "'home.index'"}]
  end

  it "resolves paths built from string constants" do
    content = <<-JS
      const prefix = '/api/v1';
      const USERS = '/users';
      router.get(`${prefix}/users`, controller.u.index);
      router.post(prefix + '/users', controller.u.create);
      router.put(USERS, controller.u.update);
      router.get('named', prefix + USERS, auth, controller.u.show);
      router.get(`${unknown}/x`, controller.u.x);
      router.get(unknown + '/y', controller.u.y);
      JS
    Noir::EggRouterExtractor.extract(content).map { |r| {r.verb, r.path} }.should eq [
      {"get", "/api/v1/users"},
      {"post", "/api/v1/users"},
      {"put", "/users"},
      {"get", "/api/v1/users"},
    ]
  end

  it "skips comments, other receivers and non-path calls" do
    content = <<-JS
      // router.get('/commented', controller.x.y);
      this.app.get('/nested', controller.x.y);
      client.get('/foreign', handler);
      router.get(`/${dynamic}`, controller.x.y);
      app.get('env');
      JS
    Noir::EggRouterExtractor.extract(content).should be_empty
  end

  it "ignores route and namespace calls inside string literals" do
    content = <<-JS
      const sample = "router.get('/phantom', controller.home.index)";
      const v1 = router.namespace('/v1');
      const other = "const v1 = router.namespace('/wrong')";
      v1.get('/real', controller.home.index);
      JS

    Noir::EggRouterExtractor.extract(content).map { |route| {route.verb, route.path} }.should eq([{"get", "/v1/real"}])
  end

  it "reads many routes of a non-ASCII router in linear time, on the right lines" do
    content = %(module.exports = app => {\n  const title = "한국어";\n) +
              (0...4000).join { |i| %(  app.router.get("/한/#{i}", controller.a.b#{i});\n) } + "};\n"
    routes = [] of Noir::EggRouterExtractor::Route
    elapsed = Time.measure { routes = Noir::EggRouterExtractor.extract(content) }
    routes.size.should eq 4000
    {routes.last.path, routes.last.handler, routes.last.line}.should eq({"/한/3999", "controller.a.b3999", 4002})
    elapsed.should be < 2.seconds
  end
end
