require "spec"
require "../../../src/miniparsers/hapi_extractor_ts"

describe "Hapi handler request bindings" do
  it "reads the actual request argument of arrow and classic handlers" do
    source = <<-JS
      server.route([
        { method: 'GET', path: '/arrow', handler: req => req.query.term },
        { method: 'POST', path: '/classic', handler: function (r, h) {
          return [r.headers['x-token'], r.state.session, r.payload];
        } }
      ]);
      JS
    routes = Noir::TreeSitterHapiExtractor.extract_routes(source)
    routes.first.query_params.should eq(["term"])
    routes.last.header_params.should eq(["x-token"])
    routes.last.cookie_params.should eq(["session"])
    routes.last.has_body?.should be_true
  end

  it "reads shorthand handlers at the route and options levels" do
    source = <<-JS
      server.route([
        { method: 'GET', path: '/books', handler(request) {
          return findBooks(request.query.term);
        } },
        { method: 'GET', path: '/editions', options: {
          async 'handler'(req) { return req.headers['x-format']; },
          helper(req) { return req.headers['x-unrelated']; }
        } },
        { method: 'GET', path: '/getter', get handler() { return createHandler(); } }
      ]);
      JS
    routes = Noir::TreeSitterHapiExtractor.extract_routes(source, include_callees: true)
    routes.map(&.path).should eq(["/books", "/editions", "/getter"])
    routes.first.query_params.should eq(["term"])
    routes.first.callees.map(&.first).should contain("findBooks")
    routes[1].header_params.should eq(["x-format"])
    routes.last.callees.should be_empty
  end

  it "unwraps typed request parameters" do
    source = "server.route({ method: 'GET', path: '/typed', handler: (req: Request, h: ResponseToolkit) => req.query.term });"
    Noir::TreeSitterHapiExtractor.extract_routes(source, path: "routes.ts").first.query_params.should eq(["term"])
  end

  it "skips the erased TypeScript this parameter" do
    source = <<-TS
      server.route({ method: 'GET', path: '/typed', handler: function (
        this: Context, request: Request, toolkit: Toolkit
      ) { return [request.query.page, toolkit.query.fake]; } });
      TS
    Noir::TreeSitterHapiExtractor.extract_routes(source, path: "routes.ts").first.query_params.should eq(["page"])
  end

  it "keeps request fields through copies and chained assignments in JavaScript" do
    source = <<-JS
      server.route({method: 'POST', path: '/update', handler(req) {
        let q, alias; q = alias = req.query;
        const headers = {...req.headers};
        if (req.state.preview) q = local;
        if ('page' in q) return [alias.sort, headers['x-id'], req.payload];
        (alias) = other;
        return alias.fake;
      }});
      JS
    route = Noir::TreeSitterHapiExtractor.extract_routes(source).first
    route.query_params.should eq(["page", "sort"])
    route.header_params.should eq(["x-id"])
    route.cookie_params.should eq(["preview"])
    route.has_body?.should be_true
  end

  it "preserves a defaulted request argument" do
    source = "server.route({ method: 'GET', path: '/default', handler: (request = {}) => request.query.term });"
    Noir::TreeSitterHapiExtractor.extract_routes(source).first.query_params.should eq(["term"])
  end

  it "reports the request key rather than nested object members" do
    source = <<-JS
      server.route({ method: 'GET', path: '/nested', handler: (request, h) => [
        request.query.user.name, request.query['user'].id,
        request.headers['x-auth'].trim(), request.state.session.value
      ] });
      JS
    route = Noir::TreeSitterHapiExtractor.extract_routes(source).first
    route.query_params.should eq(["user"])
    route.header_params.should eq(["x-auth"])
    route.cookie_params.should eq(["session"])
  end

  it "accepts bracket access to the request category" do
    source = "server.route({ method: 'GET', path: '/brackets', handler: req => req['query']['term'] });"
    Noir::TreeSitterHapiExtractor.extract_routes(source).first.query_params.should eq(["term"])
  end

  it "does not read a different object named request as the handler input" do
    source = <<-JS
      server.route({ method: 'GET', path: '/local', handler: req => {
        const request = { query: { fake: 1 }, payload: {} };
        return [request.query.fake, request.payload, req.query.real];
      } });
      JS
    route = Noir::TreeSitterHapiExtractor.extract_routes(source).first
    route.query_params.should eq(["real"])
    route.has_body?.should be_false
  end

  it "keeps captured request reads but skips a nested function's shadowing argument" do
    source = <<-JS
      server.route({ method: 'GET', path: '/closures', handler: req => {
        const read = () => req.query.captured;
        const unrelated = (req) => req.query.fake;
        return [req.query.direct, read()];
      } });
      JS
    Noir::TreeSitterHapiExtractor.extract_routes(source).first.query_params.should eq(["captured", "direct"])
  end
end

describe "Hapi request field extraction" do
  it "reads commented route values and a destructured request, ignoring the toolkit" do
    source = <<-TS
      server.route({method: /* verbs */ ['GET', 'POST'], path: /* path */ ('/lookup' as const),
        options: /* config */ {handler: /* actual handler */ (
          {query: q = {}, headers: {'x-id': id}, state: {session}}: Request, h: Toolkit
        ) => [q.page, h.query.fake, id, session]}
      });
      TS
    routes = Noir::TreeSitterHapiExtractor.extract_routes(source, path: "routes.ts")
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/lookup"}, {"POST", "/lookup"}])
    routes.first.query_params.should eq(["page"])
    routes.first.header_params.should eq(["x-id"])
    routes.first.cookie_params.should eq(["session"])
  end

  it "tracks block scoped aliases, defaults and captures without promoting writes or methods" do
    source = <<-JS
      server.route({method: 'GET', path: '/search', handler(req) {
        const {query: q, headers} = req;
        const {sort = 'asc', profile: {name}} = q;
        { const q = other; log(q.hidden); }
        values.map(({q}) => [q.fake, headers[`x-trace`]]);
        delete q.removed; q.derived = 1; q.hasOwnProperty('name');
        return [q.page, req.query[dynamic], req.query[`key-${id}`], name];
      }});
      JS
    route = Noir::TreeSitterHapiExtractor.extract_routes(source).first
    route.query_params.should eq(["sort", "profile", "page"])
    route.header_params.should eq(["x-trace"])
  end

  it "skips comments between a spread and a route table or imported binding" do
    source = <<-JS
      const local = [{method: 'GET', path: '/one', handler: r => r.query.term}];
      server.route([.../* here */local, .../* elsewhere */external]);
      JS
    refs = [] of String
    routes = Noir::TreeSitterHapiExtractor.extract_routes(source, references: refs)
    routes.map(&.path).should eq(["/one"])
    refs.should eq(["external"])
  end
end
