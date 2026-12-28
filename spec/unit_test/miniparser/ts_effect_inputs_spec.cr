require "spec"
require "../../../src/miniparsers/ts_contract_extractor"

private def effect_inputs(source : String)
  routes = Noir::TSContractExtractor.effect(source, "api.ts")
  routes.size.should eq(1)
  routes.first.params
end

describe "Effect request declarations" do
  it "detects the stable HTTP API import with an alias" do
    source = "import { HttpApiEndpoint as E } from 'effect/http-api'; E.get('list', '/items')"
    Noir::TSContractExtractor.effect(source, "api.ts").map(&.path).should eq(["/items"])
  end

  it "reads a namespace from the stable HTTP API root" do
    source = "import * as Api from 'effect/http-api'; Api.HttpApiEndpoint.post('create', '/items')"
    Noir::TSContractExtractor.effect(source, "api.tsx").map(&.method).should eq(["POST"])
  end

  it "ignores lookalike module names" do
    source = "import { HttpApiEndpoint } from 'effect/http-api-client'; HttpApiEndpoint.get('x', '/x')"
    Noir::TSContractExtractor.effect(source).should be_empty
  end

  it "reads inline query field maps" do
    effect_inputs("HttpApiEndpoint.get('list', '/items', { query: { page: Schema.Number } })").should eq([{"page", "query"}])
  end

  it "reads structured JSON payloads on an inline group member" do
    source = "HttpApiGroup.make('g').add(HttpApiEndpoint.post('save', '/i', { payload: Schema.Struct({ title: S }) }))"
    effect_inputs(source).should eq([{"title", "json"}])
  end

  it "marks bare payload maps as URL encoded forms" do
    effect_inputs("HttpApiEndpoint.post('x', '/x', { payload: { title: S } })").should eq([{"title", "form"}])
  end

  it "decodes quoted header names and ignores response declarations" do
    source = "HttpApiEndpoint.get('x','/x', { headers: { 'x-id': S }, success: { ghost: S }, error: { message: S } })"
    effect_inputs(source).should eq([{"x-id", "header"}])
  end

  it "does not count params as request body fields" do
    effect_inputs("HttpApiEndpoint.put('x', '/x/:id', { params: { id: S }, payload: Schema.Struct({ name: S }) })").should eq([{"name", "json"}])
  end

  it "uses the winning request schema after spreading options" do
    source = "const base = { query: { old: S }, headers: { token: S } }; const opts = { ...base, query: { q: S } }; HttpApiEndpoint.get('x', '/x', opts)"
    effect_inputs(source).should eq([{"q", "query"}, {"token", "header"}])
  end

  it "supports shorthand option properties" do
    source = "const payload = Schema.Struct({ sku: S }); HttpApiEndpoint.post('x', '/x', { payload })"
    effect_inputs(source).should eq([{"sku", "json"}])
  end

  it "resolves a computed option key and an aliased form" do
    source = "const key = 'payload'; const body = { email: S }; HttpApiEndpoint.post('x', '/x', { [key]: body })"
    effect_inputs(source).should eq([{"email", "form"}])
  end

  it "keeps an unknown dynamic request configuration empty" do
    effect_inputs("HttpApiEndpoint.post('x', '/x', load({ payload: { wrong: S } }))").should be_empty
  end

  it "skips shadowed options inside a factory" do
    source = "const opts = { query: { leak: S } }; function f(opts) { return HttpApiEndpoint.get('x', '/x', opts) }"
    effect_inputs(source).should be_empty
  end

  it "reads static request alternatives without duplicating shared keys" do
    source = "const variants = [Schema.Struct({ name: S }), Schema.Struct({ name: S, email: S })] as const; HttpApiEndpoint.patch('x', '/x', { payload: variants })"
    effect_inputs(source).should eq([{"name", "json"}, {"email", "json"}])
  end

  it "reads the array form of Schema Union without its metadata" do
    source = "HttpApiEndpoint.post('x', '/x', { payload: Schema.Union([Schema.Struct({ a: S }), Schema.Struct({ b: S })], { mode: 'oneOf' }) })"
    effect_inputs(source).should eq([{"a", "json"}, {"b", "json"}])
  end

  it "recognizes explicit form encoding on a piped struct" do
    source = "const body = Schema.Struct({ title: S }).pipe(HttpApiSchema.asFormUrlEncoded()); HttpApiEndpoint.post('x', '/x', { payload: body })"
    effect_inputs(source).should eq([{"title", "form"}])
  end

  it "does not trust a foreign form annotation" do
    source = "HttpApiEndpoint.post('x', '/x', { payload: Schema.Struct({ title: S }).pipe(other.asFormUrlEncoded()) })"
    effect_inputs(source).should eq([{"title", "json"}])
  end

  it "supports multipart and JSON alternatives in the same payload" do
    source = "HttpApiEndpoint.post('x', '/x', { payload: [Schema.Struct({ file: S }).pipe(HttpApiSchema.asMultipart()), Schema.Struct({ content: S })] })"
    effect_inputs(source).should eq([{"file", "form"}, {"content", "json"}])
  end

  it "treats OPTIONS payloads as query input" do
    effect_inputs("HttpApiEndpoint.options('x','/x').setPayload(Schema.Struct({ opt: S }))").should eq([{"opt", "query"}])
  end

  it "merges GET payload and query without duplicating fields" do
    source = "HttpApiEndpoint.get('x','/x', { payload: { q: S }, query: { q: S, page: S }, headers: { q: S } })"
    effect_inputs(source).should eq([{"q", "query"}, {"page", "query"}, {"q", "header"}])
  end

  it "keeps HEAD payloads out of the JSON body" do
    effect_inputs("HttpApiEndpoint.head('x', '/x', { payload: Schema.Struct({ tag: S }) })").should eq([{"tag", "query"}])
  end

  it "accepts the curried make constructor in a group" do
    source = "HttpApiGroup.make('g').add(HttpApiEndpoint.make('POST')('save', '/x', { headers: { token: S } })).prefix('/v1')"
    routes = Noir::TSContractExtractor.effect(source, "api.ts")
    routes.map { |r| {r.method, r.path, r.params} }.should eq([{"POST", "/v1/x", [{"token", "header"}]}])
  end

  it "reads a curried endpoint with a constant method and a payload setter" do
    source = "const method = 'PATCH'; HttpApiEndpoint.make(method)('save','/x').setPayload(Schema.Struct({ title: S }))"
    effect_inputs(source).should eq([{"title", "json"}])
  end

  it "keeps tagged paths on a curried endpoint" do
    source = %q(HttpApiEndpoint.make('GET')('byId')`/x/${HttpApiSchema.param("id", S)}`)
    Noir::TSContractExtractor.effect(source).map(&.path).should eq(["/x/:id"])
  end

  it "does not invent arbitrary HTTP methods" do
    Noir::TSContractExtractor.effect("HttpApiEndpoint.make('bogus')('x','/x'); other.make('GET')('x','/x')").should be_empty
  end

  it "replaces earlier headers on a named endpoint" do
    source = "const first = HttpApiEndpoint.post('x','/x').setHeaders(Schema.Struct({ old: S })); first.setHeaders(Schema.Struct({ current: S }))"
    effect_inputs(source).should eq([{"current", "header"}])
  end

  it "overwrites only the payload on a GET with URL params" do
    source = "HttpApiEndpoint.get('x','/x').setPayload(Schema.Struct({ stale: S })).setUrlParams(Schema.Struct({ q: S })).setPayload(Schema.Struct({ page: S }))"
    effect_inputs(source).sort.should eq([{"page", "query"}, {"q", "query"}])
  end

  it "clears stale search fields when the last setter is dynamic" do
    effect_inputs("HttpApiEndpoint.get('x','/x').setUrlParams(Schema.Struct({ stale: S })).setUrlParams(unknown)").should be_empty
  end
end

private def effect_snapshot(source : String, path = "api.ts")
  Noir::TSContractExtractor.effect(source, path).map { |r| {r.method, r.path, r.params, r.line} }
end

describe "Effect schema chains" do
  it "retains multi-line verb locations after imported shared schemas" do
    source = <<-TS
      import { Schema } from "effect"
      import { HttpApiGroup, HttpApiEndpoint } from "@effect/platform";
      const Body = Schema.Struct({
        title: Schema.String,
        count: Schema.optional(Schema.Number),
      })
      export const g = HttpApiGroup.make("g")
        .add(HttpApiEndpoint
          .post("create", "/items").setPayload(Body).addSuccess(Schema.Void))
        .prefix("/v1")
      TS
    effect_snapshot(source).should eq([{"POST", "/v1/items", [{"title", "json"}, {"count", "json"}], 9}])
  end

  it "shares one struct without leaking fields between methods" do
    source = <<-TS
      const Data = Schema.Struct({ name: Schema.String })
      const g = HttpApiGroup.make('g')
        .add(HttpApiEndpoint.get('a','/a').setPayload(Data))
        .add(HttpApiEndpoint.put('b','/b').setPayload(Data).setHeaders(Data))
      TS
    effect_snapshot(source).map(&.[2]).should eq([[{"name", "query"}], [{"name", "json"}, {"name", "header"}]])
  end

  it "skips success fields when reading chained schemas" do
    source = "const g = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x','/x').addSuccess(Schema.Struct({ ignore: S })).setUrlParams(Schema.Struct({ q: S })))"
    effect_inputs(source).should eq([{"q", "query"}])
  end

  it "keeps only top-level keys on nested objects and arrays" do
    source = "const g = HttpApiGroup.make('g').add(HttpApiEndpoint.put('x','/x').setPayload(Schema.Struct({ user: Schema.Struct({ id: S }), tags: Schema.Array(Schema.String) })))"
    effect_inputs(source).should eq([{"user", "json"}, {"tags", "json"}])
  end

  it "deduplicates keys per final request location" do
    source = "const g = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x','/x').setPayload(Schema.Struct({ q: S })).setUrlParams(Schema.Struct({ q: S, sort: S })).setHeaders(Schema.Struct({ q: S })))"
    effect_inputs(source).should eq([{"q", "query"}, {"sort", "query"}, {"q", "header"}])
  end

  it "replaces fields without changing the next use of a shared declaration" do
    source = <<-TS
      const Headers = Schema.Struct({ old: S })
      const g = HttpApiGroup.make('g')
        .add(HttpApiEndpoint.get('x','/x').setHeaders(Headers).setHeaders(Schema.Struct({ fresh: S })))
        .add(HttpApiEndpoint.get('y','/y').setHeaders(Headers))
      TS
    effect_snapshot(source).map(&.[2]).should eq([[{"fresh", "header"}], [{"old", "header"}]])
  end

  it "handles an empty schema in a final setter" do
    source = "const g = HttpApiGroup.make('g').add(HttpApiEndpoint.post('x','/x').setPayload(Schema.Struct({ old: S })).setPayload(Schema.Struct({})))"
    effect_inputs(source).should be_empty
  end

  it "filters path names after applying group prefixes" do
    source = "const g = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x','/x').setUrlParams(Schema.Struct({ account: S, q: S }))).prefix('/:account')"
    effect_inputs(source).should eq([{"q", "query"}])
  end

  it "keeps metadata and prefixes independent across groups" do
    source = <<-TS
      const a = HttpApiGroup.make('a').add(HttpApiEndpoint.post('a', '/a').annotate(OpenApi.Title, 'Create')).prefix('/v1')
      const b = HttpApiGroup.make('b').add(HttpApiEndpoint.get('b', '/b')).annotate(Title, 'Other')
      TS
    effect_snapshot(source).map(&.[1]).should eq(["/v1/a", "/b"])
  end

  it "restarts extraction for a late mount of a previous group" do
    source = "const a = HttpApiGroup.make('a').add(HttpApiEndpoint.post('a','/a').setPayload(Schema.Struct({ a: S }))); HttpApi.make('all').add(a).prefix('/api')"
    effect_snapshot(source).should eq([{"POST", "/api/a", [{"a", "json"}], 1}])
  end

  it "delegates uncommon schema syntax and comments" do
    source = "const key = 'x-token'; const g = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x','/x').setHeaders(Schema.Struct({ /* comment */ [key]: S })))"
    effect_inputs(source).should eq([{"x-token", "header"}])
  end

  it "keeps a setter alias from being read as a setter" do
    source = "const g = HttpApiGroup.make('g').add(HttpApiEndpoint.post('x','/x').setPayloadExtra(Schema.Struct({ ignored: S })))"
    effect_inputs(source).should be_empty
  end

  it "falls back safely on deeply nested field types" do
    nested = "Schema.Array(" * 256 + "Schema.String" + ")" * 256
    source = "const g = HttpApiGroup.make('g').add(HttpApiEndpoint.post('x','/x').setPayload(Schema.Struct({ data: #{nested} })))"
    effect_inputs(source).should eq([{"data", "json"}])
  end

  it "bounds the allocation cost of repeated header schemas" do
    source = "const g = HttpApiGroup.make('g')" + ".add(HttpApiEndpoint.get('x','/x').setHeaders(Schema.Struct({ token: Schema.String })))" * 2048
    before = GC.stats.total_bytes
    routes = Noir::TSContractExtractor.effect(source, "api.ts")
    allocated = GC.stats.total_bytes - before
    routes.size.should eq(2048)
    routes.last.params.should eq([{"token", "header"}])
    allocated.should be < 2000 * 1024
  end
end

describe "Effect request review" do
  it "rejects CONNECT outside the Effect method set" do
    Noir::TSContractExtractor.effect("HttpApiEndpoint.make('CONNECT')('x','/x')").should be_empty
  end

  it "does not use a stale mutable payload map" do
    source = "let data = { stale: S }; data = read(); HttpApiEndpoint.post('x','/x', { payload: data })"
    effect_inputs(source).should be_empty
  end

  it "does not infer query fields from mutable configuration" do
    source = "let query = { stale: S }; query = load(); HttpApiEndpoint.get('x','/x', { query })"
    effect_inputs(source).should be_empty
  end

  it "retains schema classes with v4 request options" do
    source = "class Body extends Schema.Class<Body>('Body')({ item: S }) {} HttpApiEndpoint.post('x', '/x', { payload: Body })"
    effect_inputs(source).should eq([{"item", "json"}])
  end

  it "resolves an aliased multipart builder" do
    source = "import { HttpApiEndpoint as E, HttpApiSchema as H } from 'effect/http-api'; const Upload = Schema.Struct({ file: S }).pipe(H.asMultipart()); E.post('upload', '/upload', { payload: Upload })"
    effect_inputs(source).should eq([{"file", "form"}])
  end

  it "does not confuse response-only success schemas with request options" do
    source = "HttpApiEndpoint.get('read', '/x', { success: Schema.Struct({ query: S, payload: S }), error: Schema.Struct({ headers: S }) })"
    effect_inputs(source).should be_empty
  end

  it "drops an overridden query even when its earlier declaration is wider" do
    source = "const a = { query: { old: S } }; const b = { query: { current: S } }; HttpApiEndpoint.get('x','/x', { ...a, ...b })"
    effect_inputs(source).should eq([{"current", "query"}])
  end

  it "keeps prefix filtering and request types equal across both readers" do
    source = <<-TS
      import { HttpApiGroup, HttpApiEndpoint } from '@effect/platform'
      import { Schema } from 'effect'
      const Form = Schema.Struct({ id: Schema.Number, item: Schema.String })
      const group = HttpApiGroup.make('items')
        .add(HttpApiEndpoint.post('save','/items').setPayload(Form).setHeaders(Form))
        .add(HttpApiEndpoint.get('read','/read').setUrlParams(Form))
        .prefix('/:id')
        .annotate(OpenApi.Title, 'Items')
      TS
    {"api.ts", "api.tsx", "api.js"}.each do |path|
      actual = effect_snapshot(source, path)
      actual.map(&.[2]).should eq([[{"item", "json"}, {"id", "header"}, {"item", "header"}], [{"item", "query"}]])
      actual.should eq(effect_snapshot(source + "\n/* general */", path))
    end
  end
end
