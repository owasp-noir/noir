require "spec"
require "../../../src/miniparsers/ts_contract_extractor"

private def effect_project(files)
  contracts = files.to_h { |path, source| {path, Noir::TSContractExtractor.effect_file(source, path)} }
  project = Noir::TSContractExtractor::EffectProject.new(files.keys, contracts, ->(path : String) { files[path] })
  project.requested.each do |path, names|
    project.register(path, Noir::TSContractExtractor.effect_schema_exports(files[path], path, names))
  end
  contracts.flat_map do |path, file|
    file.finish.map { |route| {path, route} }
  end
end

private def group_paths(api, group = "export const G = HttpApiGroup.make('g').add(HttpApiEndpoint.get('get', '/items'))", from = "./group", path = "group.ts")
  effect_project({"app.ts" => "import { G } from '#{from}'; #{api}", path => group}).map(&.[1].path)
end

describe "Effect project contracts" do
  it "mounts an exported const from a file without endpoint constructors in the parent" do
    group_paths("const api = HttpApi.make('a').add(G).prefix('/v1')").should eq(["/v1/items"])
  end

  it "composes class heritage from both files" do
    group_paths("export class Api extends HttpApi.make('a').add(G).prefix('/api') {}",
      "export class G extends HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/')).prefix('/orders') {}").should eq(["/api/orders"])
  end

  it "honors aliases for the API factory and the group" do
    files = {
      "app.ts"   => "import { HttpApi as A } from 'effect/http-api'; import { G as Items } from './group'; const api = A.make('a').add(Items).prefix('/v2')",
      "group.ts" => "export const G = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/x'))",
    }
    effect_project(files).map(&.[1].path).should eq(["/v2/x"])
  end

  it "resolves an emitted js extension against a ts file" do
    group_paths("const api = HttpApi.make('a').add(G).prefix('/js')", from: "./group.js").should eq(["/js/items"])
  end

  it "resolves an emitted mjs extension against an mts file" do
    group_paths("const api = HttpApi.make('a').add(G).prefix('/m')", from: "./group.mjs", path: "group.mts").should eq(["/m/items"])
  end

  it "resolves a relative directory index" do
    group_paths("const api = HttpApi.make('a').add(G).prefix('/dir')", path: "group/index.ts").should eq(["/dir/items"])
  end

  it "normalizes parent segments relative to the importer" do
    files = {
      "a/group.ts" => "export const G = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/x'))",
      "a/b/app.ts" => "import { G } from '../group.ts'; const api = HttpApi.make('a').add(G).prefix('/v2')",
    }
    effect_project(files).map(&.[1].path).should eq(["/v2/x"])
  end

  it "retains the endpoint source path and line" do
    files = {
      "api.ts" => "import { G } from './g'; const api = HttpApi.make('a').add(G).prefix('/v2')",
      "g.ts"   => "export const G = HttpApiGroup.make('g').add(\nHttpApiEndpoint.get('x', '/x'))",
    }
    effect_project(files).map { |path, route| {path, route.line, route.path} }.should eq([{"g.ts", 2, "/v2/x"}])
  end

  it "applies only later prefixes to each named group" do
    files = {
      "app.ts"   => "import { G, H } from './group'; const api = HttpApi.make('a').add(G).prefix('/one').add(H).prefix('/all')",
      "group.ts" => "export const G = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/x')); export const H = HttpApiGroup.make('h').add(HttpApiEndpoint.get('y', '/y'))",
    }
    effect_project(files).map(&.[1].path).should eq(["/all/one/x", "/all/y"])
  end

  it "leaves unmounted siblings alone" do
    group_paths("const api = HttpApi.make('a').add(G).prefix('/api')",
      "export const G = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/x')); export const H = HttpApiGroup.make('h').add(HttpApiEndpoint.get('y', '/y'))").should eq(["/api/x", "/y"])
  end

  it "reads a constant prefix through an annotation" do
    group_paths("const base = '/api'; const api = HttpApi.make('a').add(G).prefix(base).annotateMerge(meta)").should eq(["/api/items"])
  end

  it "keeps independent copies for distinct mounts" do
    group_paths("const a = HttpApi.make('a').add(G).prefix('/a'); const b = HttpApi.make('b').add(G).prefix('/b')").should eq(["/a/items", "/b/items"])
  end

  it "collapses identical mounts" do
    group_paths("const a = HttpApi.make('a').add(G).prefix('/a'); const b = HttpApi.make('b').add(G).prefix('/a')").should eq(["/a/items"])
  end

  it "filters path fields separately at each mount" do
    files = {
      "app.ts" => "import { G } from './g'; const a = HttpApi.make('a').add(G).prefix('/:id'); const b = HttpApi.make('b').add(G)",
      "g.ts"   => "export const G = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/x', {query: {id: S, q: S}}))",
    }
    effect_project(files).map(&.[1].params).should eq([[{"q", "query"}], [{"id", "query"}, {"q", "query"}]])
  end

  it "ignores a type-only group clause" do
    files = {
      "app.ts"   => "import type { G } from './group'; const api = HttpApi.make('a').add(G).prefix('/no')",
      "group.ts" => "export const G = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/x'))",
    }
    effect_project(files).map(&.[1].path).should eq(["/x"])
  end

  it "rejects ambiguous source and emitted siblings" do
    files = {
      "app.ts"   => "import { G } from './group.js'; const api = HttpApi.make('a').add(G).prefix('/no')",
      "group.ts" => "export const G = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/x'))",
      "group.js" => "export const G = HttpApiGroup.make('g').add(HttpApiEndpoint.get('y', '/y'))",
    }
    effect_project(files).map(&.[1].path).should eq(["/x", "/y"])
  end

  it "rejects an unrelated registry" do
    group_paths("const a = Registry.make('a').add(G).prefix('/no')").should eq(["/items"])
  end

  it "rejects a foreign API factory import" do
    group_paths("import { HttpApi } from 'other'; const a = HttpApi.make('a').add(G).prefix('/no')").should eq(["/items"])
  end

  it "does not match a bare package by basename" do
    group_paths("const a = HttpApi.make('a').add(G).prefix('/no')", from: "group").should eq(["/items"])
  end

  it "does not expose private declarations as groups" do
    group_paths("const a = HttpApi.make('a').add(G).prefix('/no')",
      "const G = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/x'))").should eq(["/x"])
  end

  it "rejects named access to a default class" do
    group_paths("const a = HttpApi.make('a').add(G).prefix('/no')",
      "export default class G extends HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/x')) {}").should eq(["/x"])
  end

  it "leaves mutable group declarations alone" do
    group_paths("const a = HttpApi.make('a').add(G).prefix('/no')",
      "export let G = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/x'))").should eq(["/x"])
  end

  it "rejects endpoint containers that are not groups" do
    group_paths("const a = HttpApi.make('a').add(G).prefix('/no')",
      "export const G = {foo: HttpApiEndpoint.get('x', '/x')}").should eq(["/x"])
  end

  it "does not move a group added after a prefix" do
    group_paths("const api = HttpApi.make('a').prefix('/no').add(G)").should eq(["/items"])
  end

  it "keeps dynamic mounts unresolved" do
    group_paths("const api = HttpApi.make('a').add(G).prefix(getBase())").should eq(["/items"])
  end

  it "joins a root path in the literal reader" do
    group_paths("", "const G = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/')).prefix('/items/')").should eq(["/items"])
  end

  it "joins a root path in the AST reader" do
    group_paths("", "class G extends HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/')).prefix('/items') {}").should eq(["/items"])
  end

  it "retains a non-root trailing slash" do
    group_paths("const api = HttpApi.make('a').add(G).prefix('/v1/')",
      "export const G = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/x/'))").should eq(["/v1/x/"])
  end

  it "preserves a standalone root" do
    group_paths("", "HttpApiEndpoint.get('x', '/')").should eq(["/"])
  end
end

private def project_fields(endpoint, schema = "export const Body = Schema.Struct({title: S, active: S})", specifier = "Body")
  files = {
    "api.ts"    => "import { #{specifier} } from './schema'; #{endpoint}",
    "schema.ts" => schema,
  }
  effect_project(files).map(&.[1].params)
end

describe "Effect imported request schemas" do
  it "imports a payload from a schema-only file" do
    project_fields("HttpApiEndpoint.put('x', '/x', {payload: Body})").should eq([[{"title", "json"}, {"active", "json"}]])
  end

  it "reads an aliased query schema" do
    project_fields("HttpApiEndpoint.get('x', '/x', {query: Search})", specifier: "Body as Search").should eq([[{"title", "query"}, {"active", "query"}]])
  end

  it "imports a header schema through a setter" do
    project_fields("HttpApiEndpoint.post('x', '/x').setHeaders(Body)").should eq([[{"title", "header"}, {"active", "header"}]])
  end

  it "uses the schema file's own module alias" do
    project_fields("HttpApiEndpoint.post('x', '/x').setPayload(Body)",
      "import { Schema as S } from 'effect'; export const Body = S.Struct({text: S.String})").should eq([[{"text", "json"}]])
  end

  it "respects wire keys in exported schemas" do
    project_fields("HttpApiEndpoint.post('x', '/x').setPayload(Body)",
      "export const Body = Schema.Struct({email: Schema.String.pipe(Schema.fromKey('e_mail'))})").should eq([[{"e_mail", "json"}]])
  end

  it "ignores inline type imports" do
    project_fields("HttpApiEndpoint.post('x', '/x').setPayload(Body)", specifier: "type Body").first.should be_empty
  end

  it "does not read a private schema" do
    project_fields("HttpApiEndpoint.post('x', '/x').setPayload(Body)", "const Body = Schema.Struct({bad: S})").first.should be_empty
  end

  it "does not use mutable payloads" do
    project_fields("HttpApiEndpoint.post('x', '/x').setPayload(Body)", "export let Body = Schema.Struct({bad: S})").first.should be_empty
  end

  it "does not mistake foreign structs for request fields" do
    project_fields("HttpApiEndpoint.post('x', '/x').setPayload(Body)", "import { Schema } from 'other'; export const Body = Schema.Struct({bad: S})").first.should be_empty
  end

  it "respects a parameter hiding an imported schema" do
    project_fields("function make(Body) { return HttpApiEndpoint.post('x', '/x').setPayload(Body) }").first.should be_empty
  end

  it "does not consume imported response fields" do
    project_fields("HttpApiEndpoint.post('x', '/x', {success: Body})").first.should be_empty
  end
end

describe "Effect project review" do
  it "resolves dotted source basenames" do
    group_paths("const a = HttpApi.make('a').add(G).prefix('/api')", from: "./items.group", path: "items.group.ts").should eq(["/api/items"])
  end

  it "stops at transformations returning an unknown builder" do
    group_paths("const a = HttpApi.make('a').pipe(change).add(G).prefix('/no')").should eq(["/items"])
  end

  it "does not link a group after a foreign transformation" do
    group_paths("const a = HttpApi.make('a').add(G).prefix('/no')",
      "export const G = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/x')).pipe(change)").should eq(["/x"])
  end

  it "separates schema names from different directories" do
    files = {
      "a/api.ts"  => "import { Body } from './data'; HttpApiEndpoint.post('x', '/x', {payload: Body})",
      "b/api.ts"  => "import { Body } from './data'; HttpApiEndpoint.post('y', '/y', {payload: Body})",
      "a/data.ts" => "export const Body = Schema.Struct({a: S})",
      "b/data.ts" => "export const Body = Schema.Struct({b: S})",
    }
    effect_project(files).map(&.[1].params).should eq([[{"a", "json"}], [{"b", "json"}]])
  end

  it "does not resolve re-export cycles by guessing" do
    files = {
      "app.ts" => "import { G } from './a'; const a = HttpApi.make('a').add(G).prefix('/no')",
      "a.ts"   => "export { G } from './b'",
      "b.ts"   => "export { G } from './a'; HttpApiEndpoint.get('x', '/x')",
    }
    effect_project(files).map(&.[1].path).should eq(["/x"])
  end

  it "never guesses a group outside the file set" do
    group_paths("const a = HttpApi.make('a').add(G).prefix('/no')", from: "../group").should eq(["/items"])
  end
end

describe "Effect deferred inputs" do
  it "requests only imported schemas used for direct request fields" do
    source = "import { Body, Response } from './shapes'; HttpApiEndpoint.post('x', '/x', {payload: Body, success: Response})"
    file = Noir::TSContractExtractor.effect_file(source, "api.ts")
    project = Noir::TSContractExtractor::EffectProject.new(["api.ts", "shapes.ts"], {"api.ts" => file})
    project.requested.should eq({"shapes.ts" => Set{"Body"}})
  end

  it "discards partial literal results before falling back to the syntax tree" do
    group_paths("const api = HttpApi.make('a').add(G).prefix('/api')",
      "export const G = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/x')); doSomething()").should eq(["/api/x"])
  end

  it "keeps an imported schema independent of a later setter" do
    project_fields("HttpApiEndpoint.post('x', '/x').setPayload(Body).setPayload(Schema.Struct({override: S})); HttpApiEndpoint.post('y', '/y').setPayload(Body)").should eq([
      [{"override", "json"}], [{"title", "json"}, {"active", "json"}],
    ])
  end

  it "shares imported fields across request locations without reusing path filtering" do
    project_fields("HttpApiEndpoint.get('x', '/:title', {query: Body, headers: Body})").first.should eq([
      {"active", "query"}, {"title", "header"}, {"active", "header"},
    ])
  end
end
