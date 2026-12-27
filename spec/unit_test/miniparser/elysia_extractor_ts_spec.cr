require "spec"
require "../../../src/miniparsers/elysia_extractor_ts"

describe Noir::TreeSitterElysiaExtractor do
  it "extracts chained verb routes" do
    source = <<-TS
      const app = new Elysia()
          .get('/users', () => [])
          .post('/users', ({ body }) => body)
          .listen(3000)
      TS

    routes = Noir::TreeSitterElysiaExtractor.extract_routes(source, path: "src/index.ts")
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/users"},
      {"POST", "/users"},
    ].sort)
  end

  it "joins group prefixes onto inner routes" do
    source = <<-TS
      const app = new Elysia()
          .group('/api/v1', (app) =>
              app
                  .get('/health', () => 'ok')
                  .post('/submit', ({ body }) => body)
          )
          .listen(3000)
      TS

    routes = Noir::TreeSitterElysiaExtractor.extract_routes(source, path: "src/index.ts")
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/api/v1/health"},
      {"POST", "/api/v1/submit"},
    ].sort)
  end

  it "fans out the .all verb into the standard verb set" do
    source = <<-TS
      const app = new Elysia()
          .all('/any', () => 'ok')
      TS

    routes = Noir::TreeSitterElysiaExtractor.extract_routes(source, path: "src/index.ts")
    routes.select { |r| r.path == "/any" }.map(&.verb).sort!.should eq(
      ["DELETE", "GET", "PATCH", "POST", "PUT"]
    )
  end

  it "marks a body param from the destructured handler signature" do
    source = <<-TS
      const app = new Elysia()
          .post('/submit', ({ body }) => body)
      TS

    routes = Noir::TreeSitterElysiaExtractor.extract_routes(source, path: "src/index.ts")
    routes.first.has_body?.should be_true
  end

  it "captures query, header and cookie signals from handler bodies" do
    source = <<-TS
      const app = new Elysia()
          .get('/search', ({ query }) => {
              const filter = query.filter
              return filter
          })
          .get('/trace', ({ headers }) => {
              const token = headers['x-token']
              return token
          })
          .delete('/sessions/:id', ({ params, cookie }) => {
              const session = cookie.session
              return params.id
          })
      TS

    routes = Noir::TreeSitterElysiaExtractor.extract_routes(source, path: "src/index.ts")
    search = routes.find! { |r| r.path == "/search" }
    trace = routes.find! { |r| r.path == "/trace" }
    sessions = routes.find! { |r| r.path == "/sessions/:id" }

    search.query_params.should contain("filter")
    trace.header_params.should contain("x-token")
    sessions.cookie_params.should contain("session")
    # `params.id` maps to the URL placeholder, not a query param.
    sessions.query_params.should be_empty
  end

  it "descends through transparent .guard and .use wrappers" do
    source = <<-TS
      const app = new Elysia()
          .guard({ beforeHandle: auth }, (app) =>
              app.get('/protected', () => 'secret')
          )
      TS

    routes = Noir::TreeSitterElysiaExtractor.extract_routes(source, path: "src/index.ts")
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/protected"}])
  end

  it "deduplicates repeated param signals" do
    source = <<-TS
      const app = new Elysia()
          .get('/dup', ({ query }) => {
              const a = query.filter
              const b = query.filter
              return a
          })
      TS

    routes = Noir::TreeSitterElysiaExtractor.extract_routes(source, path: "src/index.ts")
    routes.first.query_params.should eq(["filter"])
  end

  # Regression: the route/group path gates matched node type "string" only,
  # so every backtick path was invisible and the route was dropped.
  it "accepts backtick template-literal route and group paths" do
    source = <<-TS
      const app = new Elysia()
          .group(`/api/v1`, (app) =>
              app
                  .get(`/health`, () => 'ok')
                  .post(`/users/${id}`, ({ body }) => body)
          )
          .listen(3000)
      TS

    routes = Noir::TreeSitterElysiaExtractor.extract_routes(source, path: "src/index.ts")
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/api/v1/health"},
      {"POST", "/api/v1/users/{id}"},
    ].sort)
  end

  it "puts each chained route on its own verb's line" do
    source = <<-TS
      new Elysia()
        .get('/a', () => 'a')
        .get('/b', () => 'b')
        .post('/c', () => 'c')
      TS

    routes = Noir::TreeSitterElysiaExtractor.extract_routes(source, path: "src/index.ts")
    routes.map { |r| {r.path, r.line} }.sort!.should eq([{"/a", 1}, {"/b", 2}, {"/c", 3}])
  end

  it "applies the constructor prefix once across the whole chain" do
    source = <<-TS
      new Elysia({ prefix: '/v1' })
        .get('/a', () => 'a')
        .onError(() => 'err')
        .group('/g', (app) => app.get('/x', () => 'x'))
        .use(new Elysia({ prefix: `/admin` }).get('/stats', () => 's'))
        .post('/c', () => 'c')
        .listen(3000)
      const plain = new Elysia({ name: 'svc' }).get('/plain', () => 'p')
      const other = new Router({ prefix: '/no' }).get('/router', () => 'r')
      TS

    routes = Noir::TreeSitterElysiaExtractor.extract_routes(source, path: "src/index.ts")
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/plain"},
      {"GET", "/router"},
      {"GET", "/v1/a"},
      {"GET", "/v1/admin/stats"},
      {"GET", "/v1/g/x"},
      {"POST", "/v1/c"},
    ])
  end

  it "decodes escape sequences in string literals" do
    source = <<-'TS'
      new Elysia()
          .get('/say/\'hi\'', () => 'x')
          .get("/a\\b", () => 'y')
      TS

    Noir::TreeSitterElysiaExtractor.extract_routes(source, path: "src/index.ts").map(&.path).sort!.should eq([%(/a\\b), %(/say/'hi')])
  end

  it "reads typed destructuring and a return type on the TypeScript grammar" do
    source = <<-TS
      const app = new Elysia()
          .group('/v1', (app: App): App =>
              app.post('/items', async ({ body, query }: Context): Promise<Item> => save(body, query.tag))
          )
      TS

    routes = Noir::TreeSitterElysiaExtractor.extract_routes(source, path: "src/index.ts")
    routes.map { |r| {r.verb, r.path} }.should eq([{"POST", "/v1/items"}])
    routes.first.has_body?.should be_true
    routes.first.query_params.should eq(["tag"])
  end

  it "looks through as / satisfies / parens on prefixes, paths and options" do
    source = <<-TS
      export default new Elysia({ prefix: '/pa' as const })
        .get('/a' as const, () => 1)
        .group(('/g') satisfies string, (app) => app.get('/in', () => 2))
        .post('/b', () => 3, { detail: {} } satisfies object)
      export const plugin = new Elysia({ prefix: '/pb' satisfies string } as const).get('/x', () => 1)
      TS

    routes = Noir::TreeSitterElysiaExtractor.extract_routes(source, path: "src/index.ts")
    routes.map { |r| {r.verb, r.path} }.sort!.should eq([
      {"GET", "/pa/a"}, {"GET", "/pa/g/in"}, {"POST", "/pa/b"}, {"GET", "/pb/x"},
    ].sort)
  end
end

describe "Elysia handler request bindings" do
  it "only reads members of the handler context and ignores shadowed parameters" do
    source = <<-TS
      new Elysia().get('/lookup', (ctx: Context) => {
        const other = {query: {fake: 1}, body: 'no'};
        const read = (ctx: Other) => ctx.query.shadow;
        const saved = () => ctx['headers']?.['x-id'];
        return [other.query.fake, other.body, ctx.query?.real, ctx.query.user.name, saved()];
      });
      TS
    route = Noir::TreeSitterElysiaExtractor.extract_routes(source, path: "app.ts").first
    route.query_params.should eq(["real", "user"])
    route.header_params.should eq(["x-id"])
    route.has_body?.should be_false
  end

  it "follows renamed and nested destructuring and stops after reassignment" do
    source = <<-JS
      new Elysia().post('/alias', ({query: q, cookie: {session: s}, body: data}) => {
        let fields = q;
        const page = fields.page;
        fields = other;
        return [data, s.value, q['term'], fields.fake, query.unrelated];
      });
      JS
    route = Noir::TreeSitterElysiaExtractor.extract_routes(source).first
    route.query_params.should eq(["page", "term"])
    route.cookie_params.should eq(["session"])
    route.has_body?.should be_true
  end

  it "keeps reads in defaults and computed keys while ignoring shadowed catch parameters" do
    source = <<-JS
      new Elysia().get('/fallback', ctx => {
        const fields = ctx.query ?? {};
        const { limit = ctx.headers['x-limit'], ['sort']: order } = fields;
        for (const ctx of list) log(ctx.query.unrelated);
        try { return ctx.query[ctx.headers['x-field']]; }
        catch (ctx) { return ctx.query.fake; }
      });
      JS
    route = Noir::TreeSitterElysiaExtractor.extract_routes(source).first
    route.query_params.should eq(["limit", "sort"])
    route.header_params.should eq(["x-limit", "x-field"])
  end
end

describe "Elysia request field flow" do
  it "preserves typed handler bindings and ignores overwritten values" do
    source = <<-TS
      const app = new Elysia().get('/items', (ctx: Context) => {
        let q = ctx.query, h;
        try { run(); } finally { h = ctx.headers; }
        const cookie = { ...ctx.cookie };
        if ('preview' in cookie) return [q.term, h['x-id']];
        (q) = other;
        return q.fake;
      });
      TS
    route = Noir::TreeSitterElysiaExtractor.extract_routes(source, path: "app.ts").first
    route.query_params.should eq(["term"])
    route.header_params.should eq(["x-id"])
    route.cookie_params.should eq(["preview"])
    route.has_body?.should be_false
  end
end
