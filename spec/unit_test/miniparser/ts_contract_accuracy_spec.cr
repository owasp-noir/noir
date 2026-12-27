require "spec"
require "../../../src/miniparsers/ts_contract_extractor"

private def contract_routes(source : String)
  Noir::TSContractExtractor.ts_rest(source, "contract.ts")
end

private def contract_fields(schema : String)
  contract_routes("const c = initContract(); const r = c.router({ x: { method: 'POST', path: '/x', body: #{schema} } })").first.params
end

describe "TypeScript contract accuracy" do
  it "resolves method and path string constants" do
    routes = contract_routes("const method = 'GET'; const path = '/items'; const r = c.router({ x: { method, path } })")
    routes.map { |r| {r.method, r.path} }.should eq([{"GET", "/items"}])
  end

  it "resolves string concatenation without evaluating dynamic operands" do
    source = "const base = '/v1'; const r = c.router({ a: { method: 'GET', path: base + '/items' }, b: { method: 'GET', path: base + unknown } })"
    contract_routes(source).map(&.path).should eq(["/v1/items"])
  end

  it "unwraps template substitutions and chained aliases" do
    source = "const base = '/api' as const; const alias = base; const r = c.router({ x: { method: 'GET', path: `${(alias as string)}/items` } })"
    contract_routes(source).map(&.path).should eq(["/api/items"])
  end

  it "decodes quoted and template escapes" do
    source = %q(const r = c.router({ a: { method: 'GET', path: '/\x61' }, b: { method: 'GET', path: `/\u0062` } }))
    contract_routes(source).map(&.path).should eq(["/a", "/b"])
  end

  it "unwraps asserted schema constants and nested schema arguments" do
    source = "const fields = { q: z.string() } as const; const schema = z.object(fields) satisfies S; const r = c.router({ x: { method: 'GET', path: '/x', query: schema } })"
    contract_routes(source).first.params.should eq([{"q", "query"}])
  end

  it "reads spread route configuration and prefix options" do
    source = "const meta = { method: 'GET', path: '/items' }; const options = { pathPrefix: '/api' }; const r = c.router({ x: { ...meta } }, { ...options })"
    contract_routes(source).map(&.path).should eq(["/api/items"])
  end

  it "resolves static computed keys and ignores dynamic keys" do
    contract_fields("z.object({ ['known']: z.string(), [dynamic()]: z.string() })").should eq([{"known", "json"}])
  end

  it "uses the last configuration property after spreads" do
    source = "const initial = { method: 'POST', path: '/old' }; const r = c.router({ x: { ...initial, method: 'GET', path: '/new' } })"
    contract_routes(source).map { |r| {r.method, r.path} }.should eq([{"GET", "/new"}])
  end

  it "reads named ts-rest router objects once under the parent prefix" do
    source = "const entries = { x: { method: 'GET', path: '/items' } }; const r = c.router(entries, { pathPrefix: '/api' })"
    contract_routes(source).map(&.path).should eq(["/api/items"])
  end

  it "does not promote arbitrary function arguments to ts-rest routes" do
    source = "const r = c.router({ fake: example({ method: 'GET', path: '/fake' }), real: c.query({ method: 'GET', path: '/real' }) })"
    contract_routes(source).map(&.path).should eq(["/real"])
  end

  it "rejects invalid static HTTP methods" do
    source = "const r = c.router({ fake: { method: 'INVALID', path: '/fake' }, real: { method: 'TRACE', path: '/real' } })"
    contract_routes(source).map(&.path).should eq(["/real"])
    Noir::TSContractExtractor.orpc("const p = os.route({ method: 'INVALID', path: '/fake' })", "router.ts").should be_empty
  end

  it "reads named oRPC route configs" do
    source = "const cfg = { method: 'GET', path: '/items' }; const p = os.route(cfg).input(z.object({ q: z.string() }))"
    routes = Noir::TSContractExtractor.orpc(source, "router.ts")
    routes.map(&.path).should eq(["/items"])
    routes.first.params.should eq([{"q", "query"}])
  end

  it "excludes Hapi configs hidden in spreads" do
    source = "const cfg = { handler: h }; server.route({ ...cfg, method: 'GET', path: '/fake' })"
    Noir::TSContractExtractor.orpc(source, "router.ts").should be_empty
  end

  it "collects Zod union alternatives without repeated fields" do
    contract_fields("z.union([z.object({ common: z.string(), a: z.string() }), z.object({ common: z.string(), b: z.string() })])").should eq([{"common", "json"}, {"a", "json"}, {"b", "json"}])
  end

  it "collects discriminated union alternatives" do
    contract_fields("z.discriminatedUnion('kind', [z.object({ kind: z.literal('a'), a: z.string() }), z.object({ kind: z.literal('b'), b: z.string() })])").should eq([{"kind", "json"}, {"a", "json"}, {"b", "json"}])
  end

  it "collects both operands of Zod intersections" do
    contract_fields("z.intersection(z.object({ a: z.string() }), z.object({ b: z.string() }))").should eq([{"a", "json"}, {"b", "json"}])
  end

  it "collects Effect union members" do
    source = "const p = HttpApiEndpoint.post('p', '/items').setPayload(Schema.Union(Schema.Struct({ a: Schema.String }), Schema.Struct({ b: Schema.String })))"
    Noir::TSContractExtractor.effect(source, "api.ts").first.params.should eq([{"a", "json"}, {"b", "json"}])
  end

  it "reads Zod safeExtend fields" do
    contract_fields("z.object({ a: z.string() }).safeExtend({ b: z.string() })").should eq([{"a", "json"}, {"b", "json"}])
  end

  it "resolves named pick masks and respects false entries" do
    source = "const mask = { a: true, b: false }; const r = c.router({ x: { method: 'POST', path: '/x', body: z.object({ a: z.string(), b: z.string() }).pick(mask) } })"
    contract_routes(source).first.params.should eq([{"a", "json"}])
  end

  it "does not omit fields selected with false" do
    contract_fields("z.object({ a: z.string(), b: z.string() }).omit({ a: false, b: true })").should eq([{"a", "json"}])
  end

  it "deduplicates schema merge fields and repeated input names" do
    contract_fields("z.object({ shared: z.string() }).merge(z.object({ shared: z.number(), b: z.string() }))").should eq([{"shared", "json"}, {"b", "json"}])
    route = Noir::TSContractExtractor::Route.new("POST", "/x", 1)
    route.add_fields(["a", "a"], "json")
    route.add_fields(["a"], "json")
    route.params.should eq([{"a", "json"}])
  end

  it "keeps headers and cookies with the same name as path parameters" do
    route = Noir::TSContractExtractor::Route.new("GET", "/items/:id", 1)
    route.add_fields(["id"], "query")
    route.add_fields(["id"], "header")
    route.add_fields(["id"], "cookie")
    route.params.should eq([{"id", "header"}, {"id", "cookie"}])
  end

  it "keeps cached schema fields independent between pick and merge" do
    source = "const s = z.object({ a: z.string(), b: z.string() }); const r = c.router({ a: { method: 'GET', path: '/a', query: s.pick({ a: true }) }, b: { method: 'GET', path: '/b', query: s }, c: { method: 'GET', path: '/c', query: s.extend({ c: z.string() }) } })"
    routes = contract_routes(source)
    routes.map(&.params).should eq([[{"a", "query"}], [{"a", "query"}, {"b", "query"}], [{"a", "query"}, {"b", "query"}, {"c", "query"}]])
  end

  it "resolves longer schema chains and terminates schema cycles" do
    aliases = String.build { |io| 16.times { |i| io << "const s#{i} = " << (i == 0 ? "z.object({ q: z.string() })" : "s#{i - 1}") << ";" } }
    source = "#{aliases} const cycle = cycle; const r = c.router({ a: { method: 'GET', path: '/a', query: s15 }, b: { method: 'GET', path: '/b', query: cycle } })"
    routes = contract_routes(source)
    routes.map(&.params).should eq([[{"q", "query"}], [] of Tuple(String, String)])
  end

  it "terminates cyclic configuration and literal aliases" do
    source = "const a = b; const b = a; const r = c.router({ x: { method: 'GET', path: a } }, { ...a })"
    contract_routes(source).should be_empty
  end

  it "never invents schema fields for an unresolved spread" do
    contract_fields("z.object({ ...unknown, real: z.string() })").should eq([{"real", "json"}])
  end

  it "does not treat mutable string bindings as constants" do
    source = "let path = '/old'; path = '/new'; const r = c.router({ x: { method: 'GET', path } })"
    contract_routes(source).should be_empty
  end

  it "respects parameters and local bindings that shadow path constants" do
    source = "const path = '/outer'; function a(path: string) { return c.router({ x: { method: 'GET', path } }) } function b() { const path = '/inner'; return c.router({ x: { method: 'GET', path } }) } function d() { return c.router({ x: { method: 'GET', path } }) }"
    contract_routes(source).map(&.path).should eq(["/outer"])
  end

  it "consumes named router object aliases without unprefixed duplicates" do
    source = "const parts = { nested: c.router({ x: { method: 'GET', path: '/items' } }) }; const alias = parts; const r = c.router(alias, { pathPrefix: '/api' })"
    contract_routes(source).map(&.path).should eq(["/api/items"])
  end

  it "keeps constants used in parameter defaults visible in the function body" do
    source = "const path = '/outer'; function f(x = path) { return c.router({ x: { method: 'GET', path: `${path}` } }) }"
    contract_routes(source).map(&.path).should eq(["/outer"])
  end

  it "does not default an explicitly dynamic oRPC method to POST" do
    source = "const p = os.route({ method: runtimeMethod, path: '/unknown' })"
    Noir::TSContractExtractor.orpc(source, "router.ts").should be_empty
  end

  it "keeps a literal ellipsis key distinct from object spread syntax" do
    contract_fields("z.object({ '...': z.string() })").should eq([{"...", "json"}])
  end

  it "refreshes path names between field batches when a route receives a prefix" do
    route = Noir::TSContractExtractor::Route.new("GET", "/items", 1)
    route.add_fields(["q"], "query")
    route.path = "/:id/items"
    route.add_fields(["id"], "query")
    route.params.should eq([{"q", "query"}])
  end

  it "respects generator parameters and for-of bindings" do
    source = "const path = '/outer'; function* f(path: string) { yield c.router({ x: { method: 'GET', path } }) } for (const path of values) { c.router({ x: { method: 'GET', path } }) }"
    contract_routes(source).should be_empty
  end

  it "respects var bindings hoisted from a nested block" do
    source = "const path = '/outer'; function f() { if (flag) { var path = '/inner' } return c.router({ x: { method: 'GET', path } }) }"
    contract_routes(source).should be_empty
  end

  it "does not borrow var bindings from nested functions" do
    source = "const path = '/outer'; function f() { function nested() { var path = '/inner' } return c.router({ x: { method: 'GET', path } }) }"
    contract_routes(source).map(&.path).should eq(["/outer"])
  end

  it "respects switch bindings and named function expressions" do
    source = "const path = '/outer'; switch (kind) { case 1: const path = '/inner'; c.router({ x: { method: 'GET', path } }); } const f = function path() { return c.router({ x: { method: 'GET', path } }) }"
    contract_routes(source).should be_empty
  end

  it "bounds repeated spread expansion while retaining direct route properties" do
    source = String.build do |io|
      io << "const s0 = {};"
      16.times { |i| io << "const s#{i + 1} = { ...s#{i}, ...s#{i}, ...s#{i} };" }
      io << "const r = c.router({ x: { ...s16, method: 'GET', path: '/items' } })"
    end
    contract_routes(source).map(&.path).should eq(["/items"])
  end

  it "bounds expanded strings instead of allocating exponentially larger paths" do
    source = String.build do |io|
      io << "const s0 = '#{"x" * 1024}';"
      7.times { |i| io << "const s#{i + 1} = s#{i} + s#{i};" }
      io << "const r = c.router({ x: { method: 'GET', path: s7 }, y: { method: 'GET', path: `${s6}${s6}` } })"
    end
    contract_routes(source).should be_empty
  end

  it "uses the last pick and omit mask property after spreads" do
    shape = "z.object({ a: z.string(), b: z.string() })"
    contract_fields("#{shape}.pick({ ...{ a: true, b: true }, a: false })").should eq([{"b", "json"}])
    contract_fields("#{shape}.omit({ ...{ a: true, b: true }, a: false })").should eq([{"a", "json"}])
  end

  it "keeps constants used in computed method names visible inside the method" do
    source = "const path = '/outer'; class Factory { [path]() { return c.router({ x: { method: 'GET', path: `${path}` } }) } } const contract = new Factory()[path]()"
    contract_routes(source).map(&.path).should eq(["/outer"])
  end

  it "respects the inner name of a class expression without hiding unrelated constants" do
    source = "const path = '/outer'; const factory = class path { build() { return c.router({ x: { method: 'GET', path } }) } }; const other = class Factory { build() { return c.router({ x: { method: 'GET', path } }) } }"
    contract_routes(source).map(&.path).should eq(["/outer"])
  end

  it "respects local generator declarations that shadow path constants" do
    source = "const path = '/outer'; function make() { function* path() { yield 1; } return c.router({ x: { method: 'GET', path } }) }"
    contract_routes(source).should be_empty
  end

  it "respects local abstract class and enum declarations that shadow path constants" do
    source = "const path = '/outer'; function make() { abstract class path {} return c.router({ x: { method: 'GET', path } }) } function makeEnum() { enum path { Item } return c.router({ x: { method: 'GET', path } }) }"
    contract_routes(source).should be_empty
  end
end
