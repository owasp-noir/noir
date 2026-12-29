require "spec"
require "../../../src/miniparsers/ts_contract_extractor"

private def linked_effect(files)
  contracts = files.compact_map do |path, source|
    next unless source.includes?("HttpApi")
    {path, Noir::TSContractExtractor.effect_file(source, path)}
  end.to_h
  project = Noir::TSContractExtractor::EffectProject.new(files.keys, contracts, ->(path : String) { files[path] })
  project.requested.each do |path, names|
    project.register(path, Noir::TSContractExtractor.effect_schema_exports(files[path], path, names))
  end
  contracts.flat_map { |_, file| file.finish }
end

private def via_groups(body, extra = {} of String => String, ref = "G", clause = "{ G }")
  files = {
    "main.ts"         => "import #{clause} from './groups'; const api = HttpApi.make('a').add(#{ref}).prefix('/api')",
    "groups/index.ts" => body,
    "groups/leaf.ts"  => "export const G = HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/x'))",
  }
  linked_effect(files.merge(extra)).map(&.path)
end

describe "Effect re-exports" do
  it "links a named group through an index file" do
    via_groups("export { G } from './leaf'").should eq(["/api/x"])
  end

  it "follows a star to a directly exported group" do
    via_groups("export * from './leaf.js'").should eq(["/api/x"])
  end

  it "matches a namespace member through multiple stars" do
    via_groups("export * from './other'; export * from './leaf'", {"groups/other.ts" => "export const H = 1"}, "Groups.G", "* as Groups").should eq(["/api/x"])
  end

  it "resolves a renamed export and a renamed import" do
    via_groups("export { G as Items } from './leaf'", ref: "Local", clause: "{ Items as Local }").should eq(["/api/x"])
  end

  it "matches a forwarded local import" do
    via_groups("import { G as Other } from './leaf'; export { Other as G }").should eq(["/api/x"])
  end

  it "follows several renamed modules" do
    via_groups("export { M as G } from './next'", {"groups/next.ts" => "export { G as M } from './leaf'"}).should eq(["/api/x"])
  end

  it "prefers an explicit value over a star" do
    via_groups("export * from './other'; export { G } from './leaf'", {"groups/other.ts" => "export const G = 1"}).should eq(["/api/x"])
  end

  it "coalesces a diamond reaching the same declaration" do
    via_groups("export * from './left'; export * from './leaf'", {"groups/left.ts" => "export { G } from './leaf'"}).should eq(["/api/x"])
  end

  it "keeps two conflicting stars unmounted" do
    via_groups("export * from './other'; export * from './leaf'", {"groups/other.ts" => "export const G = HttpApiGroup.make('h').add(HttpApiEndpoint.get('y', '/y'))"}).should eq(["/x", "/y"])
  end

  it "does not assume an unresolved star has no matching member" do
    via_groups("export * from './leaf'; export * from './missing'").should eq(["/x"])
  end

  it "does not forward a type-only declaration" do
    via_groups("export type { G } from './leaf'").should eq(["/x"])
  end

  it "skips type-only specifiers alongside value exports" do
    via_groups("export { type G, Other } from './leaf'").should eq(["/x"])
  end

  it "does not resolve a type-only namespace" do
    via_groups("export * from './leaf'", ref: "Groups.G", clause: "type * as Groups").should eq(["/x"])
  end

  it "keeps namespace objects separate from their members" do
    via_groups("export * as G from './leaf'").should eq(["/x"])
  end

  it "does not match a computed namespace member" do
    via_groups("export * from './leaf'", ref: "Groups[key]", clause: "* as Groups").should eq(["/x"])
  end

  it "does not cross a non-reexported import" do
    via_groups("import { G } from './leaf'").should eq(["/x"])
  end

  it "honors a local value hiding a star export" do
    via_groups("export * from './leaf'; export const G = 0").should eq(["/x"])
  end

  it "honors a local function hiding a star export" do
    via_groups("export * from './leaf'; export function G() {}").should eq(["/x"])
  end

  it "stops a named cycle" do
    via_groups("export { G } from './next'", {"groups/next.ts" => "export { G } from './index'"}).should eq(["/x"])
  end

  it "bounds a deep chain" do
    extra = (1..19).to_h { |i| {"groups/m#{i}.ts", "export * from './m#{i + 1}'"} }
    extra["groups/m20.ts"] = "export * from './leaf'"
    via_groups("export * from './m1'", extra).should eq(["/x"])
  end

  it "preserves both mounts of the same re-export" do
    files = {
      "a.ts" => "import { G } from './b'; const a = HttpApi.make('a').add(G).prefix('/v1'); const b = HttpApi.make('b').add(G).prefix('/v2')",
      "b.ts" => "export * from './c'",
      "c.ts" => "export class G extends HttpApiGroup.make('g').add(HttpApiEndpoint.get('x', '/')).prefix('/x') {}",
    }
    linked_effect(files).map(&.path).should eq(["/v1/x", "/v2/x"])
  end
end

private def forwarded_input(barrel, input = "Body", clause = "{ Body }")
  files = {
    "api.ts"    => "import #{clause} from './index'; HttpApiEndpoint.post('x', '/x', {payload: #{input}})",
    "index.ts"  => barrel,
    "schema.ts" => "export const Body = Schema.Struct({name: S})",
  }
  linked_effect(files).first.params
end

private def spread_input(provider, clause = "* as Data", call = "Data.page(value)")
  files = {
    "api.ts"  => "import #{clause} from './data'; const Query = Schema.Struct({...#{call}.fields, q: S}); HttpApiEndpoint.get('x', '/x').setUrlParams(Query)",
    "data.ts" => provider,
  }
  linked_effect(files).first.params
end

describe "Effect forwarded inputs" do
  it "reads a named schema via a star" do
    forwarded_input("export * from './schema'").should eq([{"name", "json"}])
  end

  it "reads a renamed schema via a namespace" do
    forwarded_input("export { Body as Input } from './schema'", "Data.Input", "* as Data").should eq([{"name", "json"}])
  end

  it "does not follow a type-only schema export" do
    forwarded_input("export type { Body } from './schema'").should be_empty
  end

  it "reads the fixed fields of a namespace schema factory" do
    spread_input("export const page = (value) => Schema.Struct({limit: S, after: value})").sort.should eq([{"after", "query"}, {"limit", "query"}, {"q", "query"}])
  end

  it "reads the fixed fields of a named schema factory" do
    spread_input("export const page = (value) => Schema.Struct({limit: S})", "{ page }", "page(value)").sort.should eq([{"limit", "query"}, {"q", "query"}])
  end

  it "rejects factories that shadow the schema module" do
    spread_input("export const page = (Schema) => Schema.Struct({bad: S})").should eq([{"q", "query"}])
  end

  it "ignores a mutable schema factory" do
    spread_input("export let page = (s) => Schema.Struct({bad: s})").should eq([{"q", "query"}])
  end

  it "requires a direct factory return" do
    spread_input("export const page = (s) => cond ? Schema.Struct({bad: s}) : other").should eq([{"q", "query"}])
  end

  it "does not treat an ordinary struct as callable" do
    spread_input("export const page = Schema.Struct({bad: S})").should eq([{"q", "query"}])
  end

  it "requires the schema factory to be called" do
    spread_input("export const page = (s) => Schema.Struct({bad: s})", call: "Data.page").should eq([{"q", "query"}])
  end
end

private def workspace_fields(extra = {} of String => String)
  files = {
    "packages/web/package.json"            => %({"dependencies":{"@app/domain":"workspace:^"}}),
    "packages/web/src/api.ts"              => "import { Body } from '@app/domain'; HttpApiEndpoint.post('x', '/x', {payload: Body})",
    "packages/domain/package.json"         => %({"name":"@app/domain","exports":{".":{"import":"./dist/index.js"}}}),
    "packages/domain/tsconfig.build.json"  => %({"compilerOptions":{"rootDir":"src","outDir":"dist"}}),
    "packages/domain/src/index.ts"         => "export * from './schemas'",
    "packages/domain/src/schemas/index.ts" => "export { Body } from './body'",
    "packages/domain/src/schemas/body.ts"  => "export const Body = Schema.Struct({id: S})",
  }
  linked_effect(files.merge(extra)).first.params
end

describe "Effect workspace schema resolution" do
  it "follows a declared workspace entry to a nested request schema" do
    workspace_fields.should eq([{"id", "json"}])
  end

  it "requires a workspace protocol dependency" do
    workspace_fields({"packages/web/package.json" => %({"dependencies":{"@app/domain":"1.0.0"}})}).should be_empty
  end

  it "requires a matching TypeScript output mapping" do
    workspace_fields({"packages/domain/tsconfig.build.json" => %({"compilerOptions":{"rootDir":"src","outDir":"lib"}})}).should be_empty
  end

  it "handles malformed manifests without losing routes" do
    workspace_fields({"packages/domain/package.json" => "not JSON"}).should be_empty
  end

  it "rejects an ambiguous workspace name" do
    workspace_fields({"packages/other/package.json" => %({"name":"@app/domain"})}).should be_empty
  end
end
