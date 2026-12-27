require "spec"
require "../../../src/miniparsers/ts_contract_extractor"

private def input_keys(schema : String, declarations : String = "", path : String = "input.ts")
  source = "#{declarations}\nconst endpoint = os.route({ path: '/input' }).input(#{schema})"
  Noir::TSContractExtractor.orpc(source, path).first.params.map(&.[0])
end

describe "TypeScript contract schema inputs" do
  it "expands a Zod shape spread in source order" do
    input_keys("z.object({ first: s, ...Base.shape, last: s })", "const Base = z.object({ name: s, id: s })").should eq(%w[first name id last])
  end

  it "reads strict object shapes used directly" do
    input_keys("z.object(Base.shape)", "const Base = z.strictObject({ id: s })").should eq(["id"])
  end

  it "follows an alias of a shape" do
    input_keys("z.object({ ...shape })", "const Base = z.object({ id: s }); const shape = Base.shape").should eq(["id"])
  end

  it "reads an inline shape after a pick" do
    input_keys("z.object({ ...z.object({ keep: s, drop: s }).pick({ keep: true }).shape })").should eq(["keep"])
  end

  it "retains fields of a shape inside extend" do
    input_keys("z.object({ start: s }).extend(More.shape)", "const More = z.looseObject({ next: s })").should eq(%w[start next])
  end

  it "merges both alternatives of a chained or" do
    input_keys("z.object({ common: s, a: s }).or(z.object({ common: s, b: s }))").should eq(%w[common a b])
  end

  it "merges named alternatives in a longer or chain" do
    input_keys("A.or(B).or(C)", "const A = z.object({ a: s }); const B = z.object({ b: s }); const C = z.object({ c: s })").should eq(%w[a b c])
  end

  it "does not copy keys of arbitrary objects with a shape property" do
    input_keys("z.object({ ...config.shape, own: s })", "const config = { secret: s, shape: runtime }").should eq(["own"])
  end

  it "does not infer the entire schema for a non-shape member" do
    input_keys("z.object({ ...Base.other, own: s })", "const Base = z.object({ secret: s })").should eq(["own"])
  end

  it "ignores a shadowed shape receiver" do
    source = "const S = z.object({ secret: s }); function build(S) { return os.route({ path: '/x' }).input(z.object({ ...S.shape, q: s })) }"
    Noir::TSContractExtractor.orpc(source, "input.ts").first.params.should eq([{"q", "json"}])
  end

  it "bounds shape cycles and keeps direct keys" do
    input_keys("Base", "const Base = z.object({ ...Base.shape, q: s })").should eq(["q"])
  end

  it "keeps rewrites of a shared shape independent" do
    source = <<-TS
      const Base = z.object({ a: s, b: s })
      const other = z.object({ ...Base.shape, c: s }).omit({ b: true })
      const first = os.route({ path: '/1' }).input(Base)
      const second = os.route({ path: '/2' }).input(other)
      const last = os.route({ path: '/3' }).input(Base)
      TS
    routes = Noir::TSContractExtractor.orpc(source, "input.ts")
    routes.map { |r| r.params.map(&.[0]) }.should eq([%w[a b], %w[a c], %w[a b]])
  end

  it "reads named ts-rest query arguments" do
    source = "const defn = { method: 'GET', path: '/search', query: z.object({ q: s }) } as const; const api = c.router({ search: c.query(defn) })"
    routes = Noir::TSContractExtractor.ts_rest(source, "input.ts")
    routes.map(&.path).should eq(["/search"])
    routes.first.params.should eq([{"q", "query"}])
  end

  it "resolves nested ts-rest mutations with named argument aliases" do
    source = "const defn = { method: 'POST', path: '/x' }; const alias = defn; const api = c.router({ write: c.mutation(alias) }, { pathPrefix: '/api' })"
    Noir::TSContractExtractor.ts_rest(source, "input.ts").map(&.path).should eq(["/api/x"])
  end

  it "ignores a shadowed named query argument" do
    source = "const defn = { method: 'GET', path: '/wrong' }; function f(defn) { return c.router({ x: c.query(defn) }) }"
    Noir::TSContractExtractor.ts_rest(source, "input.ts").should be_empty
  end

  it "does not promote nested metadata of a wrapper without a route" do
    source = "const api = c.router({ x: c.query({ meta: { method: 'GET', path: '/wrong' } }) })"
    Noir::TSContractExtractor.ts_rest(source, "input.ts").should be_empty
  end

  it "selects the correct grammar across alternating parses" do
    %w[input.ts input.js input.tsx input.mts input.jsx input.cts input.cjs input.TSX].each do |path|
      input_keys("z.object({ label: s, ...Base.shape })", "const Base = z.object({ id: s })", path).should eq(%w[label id])
    end
  end

  it "keeps JSX siblings away from TSX route fields" do
    declarations = "const node = <Item id='unused' />; const Base = z.object({ ok: s })"
    input_keys("z.object({ ...Base.shape })", declarations, "screen.tsx").should eq(["ok"])
  end

  it "ignores comments in argument positions on Effect calls" do
    source = "const g = HttpApiGroup.make('g').add(/* a */ HttpApiEndpoint.get(/* b */ 'read', /* c */ '/x'))"
    Noir::TSContractExtractor.effect(source, "api.mts").map(&.path).should eq(["/x"])
  end

  it "unwraps typed Effect receivers and asserted paths" do
    source = "const g = HttpApiGroup.make('g').add((HttpApiEndpoint as API).post('write', ('/x' as const)))"
    Noir::TSContractExtractor.effect(source, "api.cts").map(&.path).should eq(["/x"])
  end

  it "keeps literal Unicode and escaped bytes intact" do
    source = %q(const x = HttpApiEndpoint.get('name', '/서울/é/\x61'))
    Noir::TSContractExtractor.effect(source, "api.ts").map(&.path).should eq(["/서울/é/a"])
  end

  it "reports each duplicate union field in its original position" do
    input_keys("z.union([z.object({ b: s, a: s }), z.object({ a: s, c: s })]).extend({ b: s, d: s })").should eq(%w[b a c d])
  end

  it "keeps query and header keys independent on the same route" do
    source = "const r = c.router({ x: { method: 'GET', path: '/x', query: Base, headers: Base } }); const Base = z.object({ q: s })"
    routes = Noir::TSContractExtractor.ts_rest(source, "a.ts")
    routes.first.params.should eq([{"q", "query"}, {"q", "header"}])
  end

  it "retains keys selected with a computed string literal inside a spread" do
    input_keys("z.object({ ...Base.shape })", "const key = 'x-id'; const Base = z.object({ [key]: s, [runtime()]: s })").should eq(["x-id"])
  end

  it "respects path names for a composed oRPC input" do
    source = "const Base = z.object({ id: s, name: s }); const r = os.route({ method: 'GET', path: '/x/{id}' }).input(z.object({ ...Base.shape }))"
    Noir::TSContractExtractor.orpc(source, "a.ts").first.params.should eq([{"name", "query"}])
  end

  it "does not spread a schema instance as a shape" do
    input_keys("z.object({ ...Base, keep: s })", "const Base = z.object({ hidden: s })").should eq(["keep"])
  end

  it "keeps unresolved spreads out of a named shape" do
    input_keys("z.object({ ...fields })", "const fields = { ...dynamic(), q: s }").should eq(["q"])
  end

  it "uses explicit keys after a fan-out of repeated aliases" do
    source = String.build do |io|
      io << "const s0 = { first: s };"
      12.times { |i| io << "const s#{i + 1} = { ...s#{i}, ...s#{i}, ...s#{i} };" }
    end
    input_keys("z.object({ ...s12, last: s })", source).should eq(%w[first last])
  end

  it "skips inferred keys on a mutable spread binding" do
    input_keys("z.object({ ...fields, live: s })", "let fields = { stale: s }; fields = dynamic()").should eq(["live"])
  end

  it "handles named Hono input shapes with a computed field" do
    source = <<-TS
      const Base = z.object({ ['x-id']: s })
      const x = createRoute({ method: 'get', path: '/x', request: { headers: z.object({ ...Base.shape }) } })
      TS
    Noir::TSContractExtractor.hono_openapi(source, "hono.ts").first.params.should eq([{"x-id", "header"}])
  end

  it "preserves valid neighboring calls after a parser error" do
    source = "const bad = ; const g = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/live'))"
    Noir::TSContractExtractor.effect(source, "api.ts").map(&.path).should eq(["/live"])
  end

  it "does not read configuration keys from a non-schema builder" do
    input_keys("z.object({ ...cfg.build().shape, ok: s })", "const cfg = { internal: s, build: factory }").should eq(["ok"])
  end

  it "does not read a shape from a scalar field value" do
    input_keys("z.object({ ...S.shape.name.shape, ok: s })", "const S = z.object({ name: z.string() })").should eq(["ok"])
  end

  it "preserves spread members after an aliased extension" do
    source = "const original = z.object({ a: s }); const alias = original; const extras = alias.extend({ b: s }).partial()"
    input_keys("z.object({ ...extras.shape })", source).should eq(%w[a b])
  end

  it "keeps keys after skipping a dynamic spread and a cyclic alias" do
    input_keys("z.object({ ...A, ...getFields(), known: s })", "const A = B; const B = A").should eq(["known"])
  end

  it "keeps inline schema field allocations bounded" do
    shape = (0...80).map { |i| "field#{i}: z.string()" }.join(',')
    entries = (0...100).map { |i| "r#{i}: { method: 'POST', path: '/items/:id/#{i}', body: z.object({#{shape}}) }" }.join(',')
    source = "const r = c.router({#{entries}})"
    before = GC.stats.total_bytes
    routes = Noir::TSContractExtractor.ts_rest(source, "contract.ts")
    allocated = GC.stats.total_bytes - before
    routes.size.should eq(100)
    routes.all? { |route| route.params.size == 80 }.should be_true
    allocated.should be < 2500 * 1024
  end

  it "keeps allocations bounded when scanning plain Effect endpoints" do
    source = "const g = HttpApiGroup.make('g')#{".add(HttpApiEndpoint.get('a', '/a'))" * 4096}"
    before = GC.stats.total_bytes
    routes = Noir::TSContractExtractor.effect(source, "api.ts")
    allocated = GC.stats.total_bytes - before
    routes.size.should eq(4096)
    routes.all? { |route| route.path == "/a" && route.method == "GET" }.should be_true
    allocated.should be < 3 * 1024 * 1024
  end
end
