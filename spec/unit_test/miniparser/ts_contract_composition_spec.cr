require "spec"
require "../../../src/miniparsers/ts_contract_extractor"

describe "TypeScript contract composition" do
  it "composes inner and outer ts-rest prefixes through a contract spread" do
    source = <<-TS
      const sub = c.router({ x: { method: 'GET', path: '/x' } }, { pathPrefix: '/sub' })
      const r = c.router({ ...sub }, { pathPrefix: '/api' })
      TS
    routes = Noir::TSContractExtractor.ts_rest(source, "contract.ts")
    routes.map { |r| {r.method, r.path} }.should eq([{"GET", "/api/sub/x"}])
  end

  it "preserves the outer prefix for a spread contract without its own prefix" do
    source = <<-TS
      const sub = c.router({ x: { method: 'GET', path: '/x' } })
      const r = c.router({ ...sub }, { pathPrefix: '/api' })
      TS
    routes = Noir::TSContractExtractor.ts_rest(source, "contract.ts")
    routes.map { |r| {r.method, r.path} }.should eq([{"GET", "/api/x"}])
  end

  it "mounts a spread oRPC router under its parent" do
    source = <<-TS
      const sub = os.router({ x: os.route({ method: 'GET', path: '/x' }) })
      const r = os.prefix('/api').router({ ...sub })
      TS
    routes = Noir::TSContractExtractor.orpc(source, "contract.ts")
    routes.map { |r| {r.method, r.path} }.should eq([{"GET", "/api/x"}])
  end

  it "reads inline router calls in spreads" do
    source = <<-TS
      const r = c.router({ ...c.router({ x: { method: 'GET', path: '/x' } }) }, { pathPrefix: '/api' })
      TS
    routes = Noir::TSContractExtractor.ts_rest(source, "contract.ts")
    routes.map { |r| {r.method, r.path} }.should eq([{"GET", "/api/x"}])
  end

  it "consumes a spread object holding a ts-rest contract" do
    source = <<-TS
      const entries = { a: c.router({ b: { method: 'GET', path: '/a' } }) }
      const r = c.router({ ...entries }, { pathPrefix: '/v1' })
      TS
    routes = Noir::TSContractExtractor.ts_rest(source, "contract.ts")
    routes.map { |r| {r.method, r.path} }.should eq([{"GET", "/v1/a"}])
  end

  it "consumes a spread object holding an oRPC procedure" do
    source = <<-TS
      const entries = { a: os.route({ path: '/a' }) }
      const r = os.prefix('/v1').router({ ...entries })
      TS
    routes = Noir::TSContractExtractor.orpc(source, "contract.ts")
    routes.map { |r| {r.method, r.path} }.should eq([{"POST", "/v1/a"}])
  end

  it "discards a spread body when the route supplies its own" do
    source = <<-TS
      const base = { body: z.object({ old: z.string() }) }
      const r = c.router({ a: { ...base, method: 'POST', path: '/a', body: z.object({ current: z.string() }) } })
      TS
    routes = Noir::TSContractExtractor.ts_rest(source, "contract.ts")
    routes.map { |r| {r.method, r.path} }.should eq([{"POST", "/a"}])
    routes.first.params.should eq([{"current", "json"}])
  end

  it "resolves a constant true pick value" do
    source = <<-TS
      const yes = true as const
      const r = c.router({ a: { method: 'GET', path: '/a', query: z.object({ q: z.string() }).pick({ q: yes }) } })
      TS
    routes = Noir::TSContractExtractor.ts_rest(source, "contract.ts")
    routes.map { |r| {r.method, r.path} }.should eq([{"GET", "/a"}])
    routes.first.params.should eq([{"q", "query"}])
  end

  it "resolves shorthand pick keys" do
    source = <<-TS
      const q = true
      const r = c.router({ a: { method: 'GET', path: '/a', query: z.object({ q: z.string() }).pick({ q }) } })
      TS
    routes = Noir::TSContractExtractor.ts_rest(source, "contract.ts")
    routes.map { |r| {r.method, r.path} }.should eq([{"GET", "/a"}])
    routes.first.params.should eq([{"q", "query"}])
  end

  it "resolves a constant true omit value" do
    source = <<-TS
      const yes = true as const
      const r = c.router({ a: { method: 'POST', path: '/a', body: z.object({ secret: z.string(), current: z.string() }).omit({ secret: yes }) } })
      TS
    routes = Noir::TSContractExtractor.ts_rest(source, "contract.ts")
    routes.map { |r| {r.method, r.path} }.should eq([{"POST", "/a"}])
    routes.first.params.should eq([{"current", "json"}])
  end

  it "rejects named Hapi configurations with method syntax" do
    source = <<-TS
      const cfg = { method: 'GET', path: '/hapi', handler(req, h) { return 'ok' } }
      server.route(cfg)
      TS
    routes = Noir::TSContractExtractor.orpc(source, "contract.ts")
    routes.should be_empty
  end

  it "replaces the whole body schema on an inherited route" do
    source = <<-TS
      const base = { method: 'POST', path: '/a', body: z.object({ old: z.string() }) }
      const r = c.router({ a: { ...base, body: z.object({ current: z.string() }) } })
      TS
    routes = Noir::TSContractExtractor.ts_rest(source, "contract.ts")
    routes.map { |r| {r.method, r.path} }.should eq([{"POST", "/a"}])
    routes.first.params.should eq([{"current", "json"}])
  end

  it "keeps only the winning route for a duplicate key" do
    source = <<-TS
      const entries = { a: { method: 'GET', path: '/old' } }
      const r = c.router({ ...entries, a: { method: 'GET', path: '/new' } })
      TS
    routes = Noir::TSContractExtractor.ts_rest(source, "contract.ts")
    routes.map { |r| {r.method, r.path} }.should eq([{"GET", "/new"}])
  end

  it "resolves named router options" do
    source = <<-TS
      const options = { pathPrefix: '/v1' } as const
      const r = c.router({ a: { method: 'GET', path: '/a' } }, options)
      TS
    routes = Noir::TSContractExtractor.ts_rest(source, "contract.ts")
    routes.map { |r| {r.method, r.path} }.should eq([{"GET", "/v1/a"}])
  end

  it "does not read a global schema through a parameter" do
    source = <<-TS
      const S = z.object({ outer: z.string() })
      function f(S) { return c.router({ a: { method: 'GET', path: '/a', query: S } }) }
      TS
    routes = Noir::TSContractExtractor.ts_rest(source, "contract.ts")
    routes.map { |r| {r.method, r.path} }.should eq([{"GET", "/a"}])
    routes.first.params.should be_empty
  end

  it "does not read a global route through a parameter" do
    source = <<-TS
      const a = { method: 'GET', path: '/outer' }
      function f(a) { return c.router({ a }) }
      TS
    routes = Noir::TSContractExtractor.ts_rest(source, "contract.ts")
    routes.should be_empty
  end

  it "reads union variants from a named tuple" do
    source = <<-TS
      const members = [z.object({ a: z.string() }), z.object({ b: z.string() })] as const
      const r = c.router({ a: { method: 'POST', path: '/a', body: z.union(members) } })
      TS
    routes = Noir::TSContractExtractor.ts_rest(source, "contract.ts")
    routes.map { |r| {r.method, r.path} }.should eq([{"POST", "/a"}])
    routes.first.params.should eq([{"a", "json"}, {"b", "json"}])
  end

  it "keeps an explicit method after a spread" do
    source = <<-TS
      const d = { method: 'POST' }
      const r = c.router({ a: { ...d, method: 'GET', path: '/a' } })
      TS
    routes = Noir::TSContractExtractor.ts_rest(source, "contract.ts")
    routes.map { |r| {r.method, r.path} }.should eq([{"GET", "/a"}])
  end

  it "retains the prefix on a spread shorthand procedure" do
    source = <<-TS
      const entry = os.route({ path: '/a' })
      const entries = { entry }
      const r = os.prefix('/v1').router({ ...entries })
      TS
    routes = Noir::TSContractExtractor.orpc(source, "contract.ts")
    routes.map { |r| {r.method, r.path} }.should eq([{"POST", "/v1/a"}])
  end

  it "keeps the winning mount when two spread routers declare the same key" do
    source = <<-TS
      const first = c.router({ x: { method: 'GET', path: '/gone' }, y: { method: 'GET', path: '/keep' } }, { pathPrefix: '/a' })
      const second = c.router({ x: { method: 'PATCH', path: '/new' } }, { pathPrefix: '/b' })
      const r = c.router({ ...first, ...second }, { pathPrefix: '/v2' })
      TS
    routes = Noir::TSContractExtractor.ts_rest(source, "contract.ts")
    routes.map { |r| {r.method, r.path} }.should eq([{"PATCH", "/v2/b/new"}, {"GET", "/v2/a/keep"}])
  end

  it "allows separate mounts of the same aliased oRPC router" do
    source = <<-TS
      const items = os.prefix('/items').router({ read: os.route({ path: '/one' }) })
      const alias = items
      const first = os.prefix('/a').router({ ...alias })
      const second = os.prefix('/b').router({ ...alias })
      TS
    Noir::TSContractExtractor.orpc(source, "contract.ts").map(&.path).should eq(["/a/items/one", "/b/items/one"])
  end

  it "does not resurrect a replaced oRPC procedure as a standalone route" do
    source = <<-TS
      const old = os.route({ path: '/gone' })
      const entries = { old }
      const r = os.prefix('/api').router({ ...entries, old: os.route({ path: '/live' }) })
      TS
    Noir::TSContractExtractor.orpc(source, "contract.ts").map(&.path).should eq(["/api/live"])
  end

  it "keeps dynamic keys distinct from router spreads" do
    source = <<-TS
      const entries = { x: { method: 'GET', path: '/fake' } }
      const r = c.router({ [key()]: entries, ...unknown, y: { method: 'GET', path: '/live' } })
      TS
    Noir::TSContractExtractor.ts_rest(source, "contract.ts").map(&.path).should eq(["/live"])
  end

  it "resolves chained options and false masks without leaking earlier selections" do
    source = <<-TS
      const options = { pathPrefix: '/v2' } as const
      const alias = options
      const yes = true
      const no = false
      const select = yes
      const mask = { a: yes, b: yes }
      const r = c.router({ x: { method: 'GET', path: '/x', query: z.object({ a: z.string(), b: z.string() }).pick({ ...mask, a: no, b: select }) } }, alias)
      TS
    route = Noir::TSContractExtractor.ts_rest(source, "contract.ts").first
    route.path.should eq("/v2/x")
    route.params.should eq([{"b", "query"}])
  end

  it "reads named discriminated union tuples" do
    source = <<-TS
      const members = [z.object({ kind: z.literal('x'), a: z.string() }), z.object({ kind: z.literal('y'), b: z.string() })] as const
      const variants = members
      const r = os.route({ path: '/x' }).input(z.discriminatedUnion('kind', variants))
      TS
    Noir::TSContractExtractor.orpc(source, "contract.ts").first.params.should eq([{"kind", "json"}, {"a", "json"}, {"b", "json"}])
  end

  it "rejects computed Hapi methods in spread configs but keeps unrelated methods" do
    source = <<-TS
      const key = 'handler'
      const config = { async [key](req, h) { return 'ok' } }
      server.route({ ...config, path: '/fake' })
      os.route({ path: '/real', describe() {} })
      TS
    Noir::TSContractExtractor.orpc(source, "contract.ts").map(&.path).should eq(["/real"])
  end

  it "isolates disjoint and nested shadows including cached schema hits" do
    source = <<-TS
      const S = z.object({ q: z.string() })
      function f(S) { { const S = other; os.route({ path: '/inner' }).input(S) } os.route({ path: '/outer' }).input(S) }
      const real = os.route({ path: '/real' }).input(S)
      function g({ schema: S }) { os.route({ path: '/g' }).input(S) }
      const last = os.route({ path: '/last' }).input(S)
      TS
    routes = Noir::TSContractExtractor.orpc(source, "contract.ts")
    routes.map { |r| {r.path, r.params.map(&.[0])} }.should eq([
      {"/inner", [] of String}, {"/outer", [] of String}, {"/real", ["q"]}, {"/g", [] of String}, {"/last", ["q"]},
    ])
  end

  it "stops cycles in spread aliases and preserves direct entries" do
    source = <<-TS
      const a = { ...b }
      const b = { ...a }
      const r = c.router({ ...a, x: { method: 'GET', path: '/x' } })
      TS
    Noir::TSContractExtractor.ts_rest(source, "contract.ts").map(&.path).should eq(["/x"])
  end

  it "keeps Effect template lookup allocations bounded on a deep chain" do
    # Walking to the root for every interpolation allocated over 30 MiB
    # at this size. Leave room for allocator and platform differences.
    source = String.build do |io|
      io << "const base = '/v1'; const group = HttpApiGroup.make('items')"
      1024.times { |i| io << ".add(HttpApiEndpoint.get('r#{i}', `${base}/#{i}`))" }
    end
    before = GC.stats.total_bytes
    routes = Noir::TSContractExtractor.effect(source, "api.ts")
    allocated = GC.stats.total_bytes - before
    routes.size.should eq(1024)
    routes.first.path.should eq("/v1/0")
    routes.last.path.should eq("/v1/1023")
    allocated.should be < 12 * 1024 * 1024
  end

  it "cuts recursive named router arguments without dropping their siblings" do
    source = <<-TS
      const entries = { nested: c.router(entries), list: { method: 'GET', path: '/ok' } }
      const r = c.router(entries, { pathPrefix: '/v1' })
      TS
    Noir::TSContractExtractor.ts_rest(source, "contract.ts").map(&.path).should eq(["/v1/ok"])
  end

  it "preserves Effect method lines, prefixes, named groups and payload chains" do
    source = <<-TS
      const base = '/v1'
      const users = HttpApiGroup.make('users').add(HttpApiEndpoint
        .get('get', `${base}/users`)).prefix('/api')
      const group = HttpApiGroup.make('all').add(users)
        .add(HttpApiEndpoint.post('save', '/save').setPayload(Schema.Struct({ name: Schema.String })))
        .add(other.get('fake', '/ignored'))
      TS
    routes = Noir::TSContractExtractor.effect(source, "api.ts")
    routes.map { |r| {r.method, r.path, r.line} }.should eq([{"GET", "/api/v1/users", 3}, {"POST", "/save", 5}])
    routes.last.params.should eq([{"name", "json"}])
  end
end
