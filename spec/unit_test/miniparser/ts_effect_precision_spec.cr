require "spec"
require "../../../src/miniparsers/ts_contract_extractor"

private def effect_routes_for(source : String, file = "app.ts")
  Noir::TSContractExtractor.effect(source, file).map { |r| {r.method, r.path} }
end

describe "Effect factory identity" do
  it "resolves a verb imported from the endpoint subpath" do
    source = "import { get as read } from '@effect/platform/HttpApiEndpoint'; read('list', '/items')"
    effect_routes_for(source).should eq([{"GET", "/items"}])
  end

  it "keeps the call site and options of a verb alias" do
    source = "import { HttpApiEndpoint as E } from 'effect/http-api'\nconst save = E.post\nsave('create','/items',{ payload: Schema.Struct({ title: S }) })"
    routes = Noir::TSContractExtractor.effect(source, "app.ts")
    routes.map { |r| {r.line, r.params} }.should eq([{3, [{"title", "json"}]}])
  end

  it "supports renamed destructured verbs from a module" do
    source = "import { HttpApiEndpoint as E } from 'effect/http-api'; const { delete: remove } = E; remove('x', '/x')"
    effect_routes_for(source, "api.tsx").should eq([{"DELETE", "/x"}])
  end

  it "reads a CommonJS verb directly from the endpoint module" do
    source = "const { get } = require('@effect/platform/HttpApiEndpoint'); get('x', '/x')"
    effect_routes_for(source, "app.cjs").should eq([{"GET", "/x"}])
  end

  it "follows a factory returned by make" do
    source = "const verb = 'PATCH'; const update = HttpApiEndpoint.make(verb); update('x', '/x')"
    effect_routes_for(source).should eq([{"PATCH", "/x"}])
  end

  it "follows a second immutable alias through a group mount" do
    source = "const read = HttpApiEndpoint.get; const load = read; HttpApiGroup.make('g').add(load('x', '/x')).prefix('/v1')"
    effect_routes_for(source).should eq([{"GET", "/v1/x"}])
  end

  it "supports literal bracket access on an endpoint module" do
    effect_routes_for("HttpApiEndpoint['post']('x','/x')").should eq([{"POST", "/x"}])
  end

  it "resolves a static computed verb without accepting an unknown one" do
    source = "const verb = 'get'; HttpApiEndpoint[verb]('x','/x'); HttpApiEndpoint[dynamic()]('y','/y')"
    effect_routes_for(source).should eq([{"GET", "/x"}])
  end

  it "unwraps asserted endpoint functions" do
    effect_routes_for("(HttpApiEndpoint.head as Factory)('x', '/x')").should eq([{"HEAD", "/x"}])
  end

  it "preserves a tagged path through an aliased verb" do
    source = %q(const remove = HttpApiEndpoint.del; remove('x')`/x/${HttpApiSchema.param('id', S)}`)
    effect_routes_for(source).should eq([{"DELETE", "/x/:id"}])
  end

  it "keeps setter chains on a destructured factory" do
    source = "const { post: save } = HttpApiEndpoint; save('x','/x').setHeaders(Schema.Struct({ token: S }))"
    Noir::TSContractExtractor.effect(source, "x.js").map(&.params).should eq([[{"token", "header"}]])
  end

  it "skips shadowed named verb imports inside callbacks" do
    source = "import { get } from '@effect/platform/HttpApiEndpoint'; function f(get) { get('bad','/bad') } get('x','/x')"
    effect_routes_for(source).should eq([{"GET", "/x"}])
  end

  it "rejects a type-only factory import" do
    effect_routes_for("import { type get } from '@effect/platform/HttpApiEndpoint'; get('x','/x')").should be_empty
  end

  it "rejects functions imported from unrelated endpoint subpaths" do
    effect_routes_for("import { post } from 'foreign/HttpApiEndpoint'; post('x','/x')").should be_empty
  end

  it "does not resolve a mutable factory" do
    effect_routes_for("let get = HttpApiEndpoint.get; get = other; get('x','/x')").should be_empty
  end

  it "does not use a shadowed destructured factory" do
    source = "const { post } = HttpApiEndpoint; const f = (post) => post('fake','/fake'); post('a','/a')"
    effect_routes_for(source).should eq([{"POST", "/a"}])
  end

  it "drops calls through a locally defined require" do
    source = "const require = mock; const E = require('@effect/platform/HttpApiEndpoint'); E.get('x','/x')"
    effect_routes_for(source).should be_empty
  end

  it "blocks a require hidden by a function parameter" do
    source = "function f(require) { require('@effect/platform/HttpApiEndpoint').post('x','/x') }"
    effect_routes_for(source, "app.js").should be_empty
  end

  it "keeps a usable sibling after circular aliases" do
    source = "const a = b; const b = a; a('x','/x'); HttpApiEndpoint.get('a','/a')"
    effect_routes_for(source).should eq([{"GET", "/a"}])
  end
end

describe "Effect group composition" do
  it "mounts a separately declared API under both prefixes" do
    source = "const group = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x','/x')); const child = HttpApi.make('child').add(group).prefix('/v1'); HttpApi.make('root').addHttpApi(child).prefix('/api')"
    effect_routes_for(source).should eq([{"GET", "/api/v1/x"}])
  end

  it "mounts an API class through a constant alias" do
    source = "class Child extends HttpApi.make('child').add(HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/x'))) {} const alias = Child; HttpApi.make('root').addHttpApi(alias).prefix('/v2')"
    effect_routes_for(source).should eq([{"GET", "/v2/x"}])
  end

  it "mounts an API twice without leaking a prefix between instances" do
    source = "const api = HttpApi.make('base').add(HttpApiGroup.make('g').add(HttpApiEndpoint.get('x','/x'))); HttpApi.make('a').addHttpApi(api).prefix('/a'); HttpApi.make('b').addHttpApi(api).prefix('/b')"
    effect_routes_for(source).should eq([{"GET", "/a/x"}, {"GET", "/b/x"}])
  end

  it "expands a named endpoint tuple in place" do
    source = "const items = [HttpApiEndpoint.get('x','/x'), HttpApiEndpoint.post('y','/y')] as const; HttpApiGroup.make('g').add(...items).prefix('/v1')"
    effect_routes_for(source).should eq([{"GET", "/v1/x"}, {"POST", "/v1/y"}])
  end

  it "expands a tuple of named groups" do
    source = "const a = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x','/x')); const groups = [a]; HttpApi.make('api').add(...groups).prefix('/api')"
    effect_routes_for(source).should eq([{"GET", "/api/x"}])
  end

  it "handles several levels of immutable spreads" do
    source = "const item = HttpApiEndpoint.get('x','/x'); const a = [item]; const b = [...a, HttpApiEndpoint.put('y','/y')]; const c = b; HttpApiGroup.make('g').add(...c).prefix('/api')"
    effect_routes_for(source).should eq([{"GET", "/api/x"}, {"PUT", "/api/y"}])
  end

  it "applies the current prefix only to previously spread members" do
    source = "const a = [HttpApiEndpoint.get('x','/x')]; const b = [HttpApiEndpoint.get('y','/y')]; HttpApiGroup.make('g').add(...a).prefix('/p').add(...b)"
    effect_routes_for(source).should eq([{"GET", "/p/x"}, {"GET", "/y"}])
  end

  it "rejects a tuple shadowed by a parameter" do
    source = "const a = [HttpApiEndpoint.get('x','/x')]; function f(a) { return HttpApiGroup.make('g').add(...a).prefix('/wrong') }"
    effect_routes_for(source).should eq([{"GET", "/x"}])
  end

  it "does not propagate a reassigned tuple" do
    source = "let a = [HttpApiEndpoint.get('x','/x')]; a = other; HttpApiGroup.make('g').add(...a).prefix('/wrong')"
    effect_routes_for(source).should eq([{"GET", "/x"}])
  end

  it "stops cyclic tuple expansion while keeping valid operands" do
    source = "const a = [...b, HttpApiEndpoint.get('x','/x')]; const b = [...a]; HttpApiGroup.make('g').add(...a).prefix('/p')"
    effect_routes_for(source).should eq([{"GET", "/p/x"}])
  end

  it "does not mount unrelated named endpoints on a foreign add chain" do
    source = "const item = HttpApiEndpoint.post('x','/x'); registry.add(item).prefix('/ghost')"
    effect_routes_for(source).should eq([{"POST", "/x"}])
  end

  it "keeps an inline endpoint but rejects a foreign prefix" do
    source = "other.add(HttpApiEndpoint.get('x','/x')).prefix('/ghost')"
    effect_routes_for(source).should eq([{"GET", "/x"}])
  end

  it "detects a group constructed through an imported alias" do
    source = "import { HttpApiGroup as Group, HttpApiEndpoint as E } from 'effect/http-api'; Group.make('g').add(E.get('x','/x')).prefix('/v1')"
    effect_routes_for(source).should eq([{"GET", "/v1/x"}])
  end

  it "does not attach an unrelated registry prefix to a group" do
    source = "const g = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x','/x')); other.add(g).prefix('/wrong')"
    effect_routes_for(source).should eq([{"GET", "/x"}])
  end

  it "recognizes an explicit prefix on a named endpoint" do
    source = "const endpoint = HttpApiEndpoint.post('x','/x'); endpoint.prefix('/v1')"
    effect_routes_for(source).should eq([{"POST", "/v1/x"}])
  end
end

describe "Effect tagged path identity" do
  it "uses positions for unnamed schema substitutions" do
    source = %q(HttpApiEndpoint.get('p')`/parts/${Schema.String}/${Schema.NumberFromString}`)
    effect_routes_for(source).should eq([{"GET", "/parts/:0/:1"}])
  end

  it "counts named substitutions in later positional indices" do
    source = %q(HttpApiEndpoint.get('p')`/a/${HttpApiSchema.param('id', Schema.String)}/${Schema.UUID}`)
    effect_routes_for(source).should eq([{"GET", "/a/:id/:1"}])
  end

  it "follows a typed alias of an unnamed schema" do
    source = %q(import { Schema as S } from 'effect'; const id = S.NonEmptyString; HttpApiEndpoint.get('p')`/a/${id}`)
    effect_routes_for(source).should eq([{"GET", "/a/:0"}])
  end

  it "keeps a named optional schema optional" do
    source = %q(const p = HttpApiSchema.param('code', Schema.optional(Schema.String)); HttpApiEndpoint.get('p')`/a/${p}`)
    effect_routes_for(source).should eq([{"GET", "/a/:code?"}])
  end

  it "preserves an unnamed optional schema from a namespace import" do
    source = %q(import * as S from 'effect/Schema'; HttpApiEndpoint.get('p')`/a/${S.optional(S.String)}`)
    effect_routes_for(source).should eq([{"GET", "/a/:0?"}])
  end

  it "resolves an optional schema passed through a constant" do
    source = %q(const opt = Schema.optional(Schema.String); const p = HttpApiSchema.param('code', opt); HttpApiEndpoint.get('p')`/a/${p}`)
    effect_routes_for(source).should eq([{"GET", "/a/:code?"}])
  end

  it "does not guess positions for foreign schema members" do
    source = %q(import { Schema } from 'other'; HttpApiEndpoint.get('p')`/a/${Schema.String}`)
    effect_routes_for(source).should be_empty
  end

  it "rejects a local parameter masking the schema namespace" do
    source = %q(function read(Schema) { return HttpApiEndpoint.get('p')`/a/${Schema.String}` })
    effect_routes_for(source).should be_empty
  end

  it "rejects an unresolved param factory without a schema" do
    source = %q(HttpApiEndpoint.get('p')`/a/${HttpApiSchema.param('id')}`)
    effect_routes_for(source).should be_empty
  end

  it "does not assign positions to arbitrary calls on the schema module" do
    source = %q(HttpApiEndpoint.get('p')`/a/${Schema.loadAnything()}`)
    effect_routes_for(source).should be_empty
  end
end

describe "Effect precision review" do
  it "supports the v4 query factory without changing its payload location" do
    source = "import { HttpApiEndpoint as E } from 'effect/http-api'; E.query('search', '/search', { payload: Schema.Struct({ term: S }) })"
    routes = Noir::TSContractExtractor.effect(source, "api.ts")
    routes.map { |r| {r.method, r.params} }.should eq([{"QUERY", [{"term", "json"}]}])
  end

  it "preserves query routes in literal chains" do
    source = "const g = HttpApiGroup.make('g').add(HttpApiEndpoint.query('search', '/search'))"
    effect_routes_for(source).should eq([{"QUERY", "/search"}])
  end

  it "recognizes additions on a previously empty group" do
    source = "const base = HttpApiGroup.make('g'); base.add(HttpApiEndpoint.get('x','/x')).prefix('/v')"
    effect_routes_for(source).should eq([{"GET", "/v/x"}])
  end

  it "does not combine a mutable group with a later mount" do
    source = "let g = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x','/x')); g = other; HttpApi.make('api').add(g).prefix('/wrong')"
    effect_routes_for(source).should eq([{"GET", "/x"}])
  end

  it "does not accept a user-defined function named require" do
    source = "function require(name) { return other }; const E = require('@effect/platform/HttpApiEndpoint'); E.get('x','/x')"
    effect_routes_for(source).should be_empty
  end

  it "blocks imported aliases hidden by a catch parameter" do
    source = "import { get as read } from '@effect/platform/HttpApiEndpoint'; try {} catch (read) { read('ghost','/ghost') } read('x','/x')"
    effect_routes_for(source).should eq([{"GET", "/x"}])
  end

  it "preserves prefixes on a class extending an empty API" do
    source = "class Empty extends HttpApi.make('root') {} const g = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x','/x')); Empty.add(g).prefix('/api')"
    effect_routes_for(source).should eq([{"GET", "/api/x"}])
  end

  it "keeps nested endpoints out of foreign registry prefixes" do
    source = "const registry = { entry: HttpApiEndpoint.get('x','/x') }; registry.add(other).prefix('/ghost')"
    effect_routes_for(source).should eq([{"GET", "/x"}])
  end

  it "continues after a very long alias chain" do
    source = String.build do |io|
      io << "const read0 = HttpApiEndpoint.get;"
      300.times { |i| io << "const read#{i + 1} = read#{i};" }
      io << "read300('x', '/unknown'); HttpApiEndpoint.post('y', '/safe')"
    end
    effect_routes_for(source).should eq([{"POST", "/safe"}])
  end
end

describe "Effect ownership boundaries" do
  it "keeps an empty builder through metadata before mounting" do
    source = "const base = HttpApiGroup.make('g').annotate(Title, 'group'); base.add(HttpApiEndpoint.get('x','/x')).prefix('/v1')"
    effect_routes_for(source).should eq([{"GET", "/v1/x"}])
  end

  it "does not consume a declaration for a non-array spread" do
    source = "const endpoint = HttpApiEndpoint.get('a','/a'); HttpApiGroup.make('g').add(...endpoint, HttpApiEndpoint.post('b','/b')).prefix('/v')"
    effect_routes_for(source).should eq([{"GET", "/a"}, {"POST", "/v/b"}])
  end

  it "resolves group constructors accessed through a namespace" do
    source = "import * as P from 'effect/http-api'; P.HttpApiGroup.make('g').add(P.HttpApiEndpoint.get('x','/x')).prefix('/g')"
    effect_routes_for(source).should eq([{"GET", "/g/x"}])
  end

  it "respects a foreign module that happens to call make" do
    source = "const endpoint = HttpApiEndpoint.get('x','/x'); Other.make('g').add(endpoint).prefix('/wrong')"
    effect_routes_for(source).should eq([{"GET", "/x"}])
  end

  it "does not infer a builder from a foreign function argument" do
    source = "const registry = collect(HttpApiEndpoint.get('x','/x')); registry.add(other).prefix('/wrong')"
    effect_routes_for(source).should eq([{"GET", "/x"}])
  end

  it "keeps computed verbs on the correct source line" do
    source = "HttpApiEndpoint[\n'get'\n]('x', '/x')"
    Noir::TSContractExtractor.effect(source, "app.mts").map(&.line).should eq([2])
  end

  it "records numeric path params without affecting the request schema" do
    source = %q(HttpApiEndpoint.get('p')`/x/${Schema.String}`.setUrlParams(Schema.Struct({ q: S })))
    Noir::TSContractExtractor.effect(source, "api.ts").map(&.params).should eq([[{"0", "path"}, {"q", "query"}]])
  end

  it "distinguishes a CommonJS Schema alias from another package" do
    source = %q(const { Schema: S } = require('effect'); HttpApiEndpoint.get('p')`/x/${S.String}`)
    effect_routes_for(source, "app.cjs").should eq([{"GET", "/x/:0"}])
  end

  it "does not let a same-file declaration impersonate an imported verb" do
    source = "const get = client.get; const { post } = other; get('a','/a'); post('b','/b'); HttpApiEndpoint.patch('c','/c')"
    effect_routes_for(source).should eq([{"PATCH", "/c"}])
  end
end
