require "spec"
require "../../../src/miniparsers/ts_contract_extractor"

private def effect_paths(source : String, path = "api.ts")
  Noir::TSContractExtractor.effect(source, path).map(&.path)
end

describe "Effect HttpApi extraction" do
  it "resolves a named platform import" do
    effect_paths("import { HttpApiEndpoint as E } from '@effect/platform'; E.get('a', '/a')").should eq(["/a"])
  end

  it "resolves a namespace subpath in JavaScript" do
    effect_paths("import * as Api from '@effect/platform/HttpApiEndpoint'; Api.del('a', '/a')", "app.js").should eq(["/a"])
  end

  it "resolves an unstable httpapi alias in TSX" do
    effect_paths("import { HttpApiEndpoint as End } from 'effect/unstable/httpapi'; End.head('a', '/a')", "app.tsx").should eq(["/a"])
  end

  it "recognizes a qualified platform namespace" do
    effect_paths("import * as P from '@effect/platform'; P.HttpApiEndpoint.get('a', '/a')").should eq(["/a"])
  end

  it "does not infer an arbitrary namespace from a property" do
    effect_paths("other.HttpApiEndpoint.get('a', '/a')").should be_empty
  end

  it "rejects an unrelated package using the canonical name" do
    effect_paths("import { HttpApiEndpoint } from 'other'; HttpApiEndpoint.get('a', '/a')").should be_empty
  end

  it "retains local re-exports" do
    effect_paths("import { HttpApiEndpoint } from './api'; HttpApiEndpoint.get('a', '/a')").should eq(["/a"])
  end

  it "ignores whole type imports" do
    effect_paths("import type { HttpApiEndpoint } from '@effect/platform'; HttpApiEndpoint.get('a', '/a')").should be_empty
  end

  it "ignores type specifiers next to value imports" do
    effect_paths("import { type HttpApiEndpoint, HttpApiGroup } from '@effect/platform'; HttpApiEndpoint.get('a', '/a')").should be_empty
  end

  it "excludes a local object with the canonical name" do
    effect_paths("const HttpApiEndpoint = { get() {} }; HttpApiEndpoint.get('a', '/a')").should be_empty
  end

  it "preserves a require of the endpoint module" do
    effect_paths("const HttpApiEndpoint = require('@effect/platform/HttpApiEndpoint'); HttpApiEndpoint.get('a', '/a')", "app.cjs").should eq(["/a"])
  end

  it "respects shadowing by a destructured parameter" do
    source = "function f({ HttpApiEndpoint }) { HttpApiEndpoint.get('x', '/x') } HttpApiEndpoint.get('a', '/a')"
    effect_paths(source).should eq(["/a"])
  end

  it "keeps a named import outside a shadowing block" do
    source = "import { HttpApiEndpoint as E } from '@effect/platform'; { const E = fake; E.get('x', '/x') } E.get('a', '/a')"
    effect_paths(source).should eq(["/a"])
  end

  it "follows a const endpoint alias" do
    effect_paths("const E = HttpApiEndpoint; E.get('a', '/a')").should eq(["/a"])
  end

  it "does not propagate a mutable endpoint alias" do
    effect_paths("let E = HttpApiEndpoint; E = fake; E.get('a', '/a')").should be_empty
  end

  it "resolves a named group through a const alias before mounting" do
    source = "const g = HttpApiGroup.make('g').add(HttpApiEndpoint.get('a', '/a')); const h = g; HttpApi.make('root').add(h).prefix('/v1')"
    effect_paths(source).should eq(["/v1/a"])
  end

  it "stops a cycle of group aliases without hiding adjacent endpoints" do
    effect_paths("const a = b; const b = a; HttpApi.make('g').add(a, HttpApiEndpoint.get('a', '/a'))").should eq(["/a"])
  end

  it "uses the parameter name from an inline tagged substitution" do
    effect_paths(%q(HttpApiEndpoint.get('a')`/items/${HttpApiSchema.param('id', S)}`)).should eq(["/items/:id"])
  end

  it "resolves a schema alias and constant parameter key" do
    source = %q(import { HttpApiSchema as H } from '@effect/platform'; const key = 'sku'; HttpApiEndpoint.get('a')`/items/${H.param(key, S)}`)
    effect_paths(source).should eq(["/items/:sku"])
  end

  it "unwraps a typed reference to a parameter" do
    source = %q(const p = HttpApiSchema.param('id', S); HttpApiEndpoint.get('a')`/a/${(p as Param)}`)
    effect_paths(source).should eq(["/a/:id"])
  end

  it "keeps identifiers from imported tagged parameters" do
    effect_paths(%q(HttpApiEndpoint.get('a')`/a/${id}`)).should eq(["/a/:id"])
  end

  it "does not turn a call into path text" do
    effect_paths(%q(HttpApiEndpoint.get('a')`/a/${getPath()}`)).should be_empty
  end

  it "rejects a foreign inline param builder" do
    effect_paths(%q(HttpApiEndpoint.get('a')`/a/${other.param('id', S)}`)).should be_empty
  end

  it "omits a tagged route with a dynamic parameter key" do
    effect_paths(%q(HttpApiEndpoint.get('a')`/a/${HttpApiSchema.param(dynamic(), S)}`)).should be_empty
  end

  it "retains the fields chained after a tagged path" do
    source = %q(HttpApiEndpoint.post('a')`/a/${HttpApiSchema.param('id', S)}`.setPayload(Schema.Struct({ title: S })))
    Noir::TSContractExtractor.effect(source, "a.ts").map { |r| {r.path, r.params} }.should eq([{"/a/:id", [{"title", "json"}]}])
  end
end

describe "Effect literal groups" do
  it "keeps verb lines across CRLF and Unicode" do
    source = "export const g = HttpApiGroup.make('항목')\r\n.add(HttpApiEndpoint\r\n .get('조회', '/서울/é'))"
    Noir::TSContractExtractor.effect(source, "api.ts").map { |r| {r.path, r.line} }.should eq([{"/서울/é", 3}])
  end

  it "maps every supported verb in a multi-argument add" do
    verbs = %w[get post put patch del delete head options]
    args = verbs.map { |verb| "HttpApiEndpoint.#{verb}('#{verb}', '/#{verb}')" }
    source = "const g = HttpApiGroup.make('g').add(#{args.join(", ")})"
    Noir::TSContractExtractor.effect(source, "api.js").map(&.method).should eq(%w[GET POST PUT PATCH DELETE DELETE HEAD OPTIONS])
  end

  it "applies prefixes only to preceding routes in the current group" do
    source = <<-TS
      import { HttpApiGroup, HttpApiEndpoint } from '@effect/platform'
      const one = HttpApiGroup.make('a').add(HttpApiEndpoint.get('a', '/a'))
      export const two = HttpApiGroup.make("b")
        .add(HttpApiEndpoint.get("b", "/b")).prefix('/v1/')
        .add(HttpApiEndpoint.get("c", "c")).prefix('/api')
      TS
    effect_paths(source).should eq(["/a", "/api/v1/b", "/api/c"])
  end

  it "matches general extraction for constants and literal punctuation" do
    source = <<-TS
      import { HttpApiEndpoint, HttpApiGroup } from "effect/unstable/httpapi";
      const base = '/v2';
      export const group = HttpApiGroup.make('items')
        .add(HttpApiEndpoint.post('create', `${base}/items`))
        .add(HttpApiEndpoint.del('delete', '/items/:id'), HttpApiEndpoint.get('read', '/x); // y'))
        .prefix('/a');
      TS
    {"api.ts", "api.tsx", "api.js"}.each do |path|
      actual = Noir::TSContractExtractor.effect(source, path)
      general = Noir::TSContractExtractor.effect(source + "\n/* end */", path)
      actual.map { |r| {r.method, r.path, r.line} }.should eq(general.map { |r| {r.method, r.path, r.line} })
      actual.map(&.path).should eq(["/a/v2/items", "/a/items/:id", "/a/x); // y"])
    end
  end

  it "discards partial results when a later group mounts the first" do
    source = "const first = HttpApiGroup.make('one').add(HttpApiEndpoint.get('a','/a')); const api = HttpApi.make('all').add(first).prefix('/v2')"
    effect_paths(source).should eq(["/v2/a"])
  end

  it "handles comments and strings containing fake builders" do
    source = <<-TS
      // const g = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x','/fake'))
      const s = "HttpApiEndpoint.post('x','/fake')"
      const h = HttpApiGroup.make('h').add(HttpApiEndpoint.get('a', /* path */ '/a'))
      TS
    effect_paths(source).should eq(["/a"])
  end

  it "delegates escaped literals to the general parser" do
    source = %q(const g = HttpApiGroup.make('g').add(HttpApiEndpoint.get('a','/a\x2fb')))
    effect_paths(source).should eq(["/a/b"])
  end

  it "does not emit unknown interpolations or drop valid siblings" do
    source = %q(const g = HttpApiGroup.make('g').add(HttpApiEndpoint.get('a','/a')).add(HttpApiEndpoint.get('b', `${unknown}/b`)))
    effect_paths(source).should eq(["/a"])
  end

  it "respects the expanded string budget on templates" do
    path = "/" * Noir::TSContractExtractor::MAX_EXPANDED_STRING_BYTES
    source = "const base = '#{path}'; const g = HttpApiGroup.make('g').add(HttpApiEndpoint.get('a', `${base}/a`))"
    effect_paths(source).should be_empty
  end

  it "retains payload and headers on a mixed chain" do
    source = "const g = HttpApiGroup.make('g').add(HttpApiEndpoint.get('a','/a')).add(HttpApiEndpoint.post('b','/b').setPayload(Schema.Struct({ name: S })).setHeaders(Schema.Struct({ token: S })))"
    Noir::TSContractExtractor.effect(source).map(&.params).should eq([[] of Tuple(String, String), [{"name", "json"}, {"token", "header"}]])
  end

  it "handles deeply chained groups through the general parser" do
    source = "/* generated */ const g = HttpApiGroup.make('g')#{".add(HttpApiEndpoint.get('a', '/a'))" * 5000}.prefix('/v1')"
    routes = Noir::TSContractExtractor.effect(source, "api.ts")
    routes.size.should eq(5000)
    routes.last.path.should eq("/v1/a")
  end

  it "bounds allocations for distinct literal routes with imports" do
    source = String.build do |io|
      io << "import { HttpApiGroup, HttpApiEndpoint } from '@effect/platform'\nexport const g = HttpApiGroup.make('g')"
      4096.times { |i| io << "\n.add(HttpApiEndpoint.get('r#{i}', '/items/#{i}'))" }
    end
    before = GC.stats.total_bytes
    routes = Noir::TSContractExtractor.effect(source, "api.ts")
    allocated = GC.stats.total_bytes - before
    routes.size.should eq(4096)
    routes.last.line.should eq(4098)
    allocated.should be < 1200 * 1024
  end
end

describe "Effect binding and fallback review" do
  it "rejects a top-level function masking the endpoint module" do
    effect_paths("function HttpApiEndpoint() {} HttpApiEndpoint.get('x', '/x')").should be_empty
  end

  it "rejects a destructured member of an unrelated object" do
    effect_paths("const { HttpApiEndpoint } = other; HttpApiEndpoint.get('x', '/x')").should be_empty
  end

  it "tracks a renamed destructured CommonJS import" do
    source = "const { HttpApiEndpoint: E } = require('@effect/platform'); E.get('a', '/a')"
    effect_paths(source, "api.cjs").should eq(["/a"])
  end

  it "rejects a shadowed platform namespace" do
    source = "import * as P from '@effect/platform'; const f = (P) => P.HttpApiEndpoint.get('x', '/x'); P.HttpApiEndpoint.get('a', '/a')"
    effect_paths(source).should eq(["/a"])
  end

  it "does not treat a mutable path binding as an imported parameter" do
    source = %q(let p = HttpApiSchema.param('id', S); p = dynamic(); HttpApiEndpoint.get('a')`/a/${p}`)
    effect_paths(source).should be_empty
  end

  it "does not read a shadowed tagged parameter through the outer declaration" do
    source = %q(const p = HttpApiSchema.param('id', S); function f(p) { return HttpApiEndpoint.get('a')`/a/${p}` })
    effect_paths(source).should be_empty
  end

  it "does not propagate a shadowed schema module" do
    source = %q(function f(HttpApiSchema) { return HttpApiEndpoint.get('a')`/a/${HttpApiSchema.param('id', S)}` })
    effect_paths(source).should be_empty
  end

  it "keeps endpoints passed through unrelated setters" do
    effect_paths("other.setHeaders(HttpApiEndpoint.get('a', '/a'))").should eq(["/a"])
  end

  it "preserves explicit constant template whitespace" do
    source = %q(const base = '/start'; const g = HttpApiGroup.make('g').add(HttpApiEndpoint.get('a', `${base } end`)))
    effect_paths(source).should eq(["/start end"])
  end

  it "avoids building a second route list before a final annotation" do
    source = "const g = HttpApiGroup.make('g')#{".add(HttpApiEndpoint.get('a', '/a'))" * 4096}.annotate(Title, 'group')"
    before = GC.stats.total_bytes
    routes = Noir::TSContractExtractor.effect(source, "api.ts")
    allocated = GC.stats.total_bytes - before
    routes.size.should eq(4096)
    allocated.should be < 2200 * 1024
  end
end

describe "Effect token boundaries" do
  it "does not split one method into add and prefix" do
    source = "const g = HttpApiGroup.make('g').add(HttpApiEndpoint.get('a', '/a')).addprefix('/b')"
    effect_paths(source).should eq(["/a"])
  end

  it "rejects a literal-shaped group shadowing the module" do
    source = "const HttpApiEndpoint = 'other'; const g = HttpApiGroup.make('g').add(HttpApiEndpoint.get('a', '/a'))"
    effect_paths(source).should be_empty
  end
end
