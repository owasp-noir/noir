require "spec"
require "../../../src/miniparsers/ts_contract_extractor"

# Count lazy resolution reads separately from the initial contract scan
# and the final schema extraction pass. These assertions do not time CI.
private def effect_link_reads(files)
  contracts = files.compact_map do |path, source|
    next unless source.includes?("HttpApi")
    {path, Noir::TSContractExtractor.effect_file(source, path)}
  end.to_h
  reads = Hash(String, Int32).new(0)
  reader = ->(path : String) do
    reads[path] += 1
    files[path]
  end
  project = Noir::TSContractExtractor::EffectProject.new(files.keys, contracts, reader)
  project.requested.each do |path, names|
    project.register(path, Noir::TSContractExtractor.effect_schema_exports(files[path], path, names))
  end
  {contracts.flat_map { |_, file| file.finish }, reads}
end

private def effect_link_groups
  {
    "api.ts"          => "import { A, B } from './groups'; const api = HttpApi.make('api').add(A).add(B).prefix('/v1')",
    "groups/index.ts" => "export * from './a'; export * from './b'",
    "groups/a.ts"     => "export const A = HttpApiGroup.make('a').add(HttpApiEndpoint.get('a', '/a'))",
    "groups/b.ts"     => "export class B extends HttpApiGroup.make('b').add(HttpApiEndpoint.get('b', '/b')) {}",
  }
end

describe "Effect dependency resolution cost" do
  it "reads a shared index once without re-parsing either endpoint file" do
    routes, reads = effect_link_reads(effect_link_groups)
    routes.map(&.path).should eq(["/v1/a", "/v1/b"])
    reads.should eq({"groups/index.ts" => 1})
  end

  it "retains non-group exports when ruling out ambiguous stars" do
    files = effect_link_groups
    files["groups/a.ts"] += "; export const B = 'another value'"
    routes, reads = effect_link_reads(files)
    routes.map(&.path).should eq(["/v1/a", "/b"])
    reads.has_key?("groups/a.ts").should be_false
  end

  it "retains exported functions when a literal parse falls back" do
    files = effect_link_groups
    files["groups/a.ts"] += "; export function B() {}"
    routes, reads = effect_link_reads(files)
    routes.map(&.path).should eq(["/v1/a", "/b"])
    reads.has_key?("groups/a.ts").should be_false
  end

  it "still follows indirect exports in modules that declare their own endpoints" do
    files = effect_link_groups
    files["groups/index.ts"] = "export * from './a'"
    files["groups/a.ts"] += "; export { B } from './b.js'"
    routes, reads = effect_link_reads(files)
    routes.map(&.path).should eq(["/v1/a", "/v1/b"])
    reads["groups/a.ts"].should eq(1)
  end

  it "checks a shared direct schema provider once for multiple consumers" do
    files = {
      "a.ts"      => "import { A } from './inputs'; HttpApiEndpoint.get('a', '/a', {query: A})",
      "b.ts"      => "import { B } from './inputs'; HttpApiEndpoint.get('b', '/b', {query: B})",
      "inputs.ts" => "export const A = Schema.Struct({a: S}), B = Schema.Struct({b: S})",
    }
    routes, reads = effect_link_reads(files)
    routes.map(&.params).should eq([[{"a", "query"}], [{"b", "query"}]])
    reads["inputs.ts"].should eq(1)
  end

  it "does not use a direct schema hint as proof of a star export" do
    files = effect_link_groups
    files["groups/index.ts"] += "; export * from '../inputs'"
    files["inputs.ts"] = "export const Input = Schema.Struct({q: S})"
    files = {"first.ts" => "import { Input } from './inputs'; HttpApiEndpoint.get('q', '/q', {query: Input})"}.merge(files)
    routes, _ = effect_link_reads(files)
    routes.map(&.path).should eq(["/q", "/v1/a", "/v1/b"])
  end

  it "distinguishes the same import spelling in different directories" do
    files = {
      "a/api.ts" => "import { G } from './g'; const api = HttpApi.make('a').add(G).prefix('/one')",
      "b/api.ts" => "import { G } from './g'; const api = HttpApi.make('b').add(G).prefix('/two')",
      "a/g.ts"   => "export const G = HttpApiGroup.make('a').add(HttpApiEndpoint.get('x', '/a'))",
      "b/g.ts"   => "export const G = HttpApiGroup.make('b').add(HttpApiEndpoint.get('x', '/b'))",
    }
    routes, _ = effect_link_reads(files)
    routes.map(&.path).should eq(["/one/a", "/two/b"])
  end

  it "shares workspace resolution across subdirectories of a package" do
    files = {
      "packages/app/package.json"         => %({"dependencies":{"@app/data":"workspace:*"}}),
      "packages/app/a/api.ts"             => "import { Input } from '@app/data'; HttpApiEndpoint.get('x', '/x', {query: Input})",
      "packages/app/b/api.ts"             => "import { Input } from '@app/data'; HttpApiEndpoint.get('y', '/y', {query: Input})",
      "packages/data/package.json"        => %({"name":"@app/data","exports":{".":{"import":"./dist/index.js"}}}),
      "packages/data/tsconfig.build.json" => %({"compilerOptions":{"rootDir":"src","outDir":"dist"}}),
      "packages/data/src/index.ts"        => "export const Input = Schema.Struct({id: S})",
    }
    routes, reads = effect_link_reads(files)
    routes.map(&.params).should eq([[{"id", "query"}], [{"id", "query"}]])
    reads["packages/data/tsconfig.build.json"].should eq(1)
    reads["packages/data/package.json"].should eq(1)
  end

  it "keeps match and ambiguity decisions local to the scan" do
    files = effect_link_groups
    effect_link_reads(files)[0].map(&.path).should eq(["/v1/a", "/v1/b"])
    files["groups/a.js"] = files["groups/a.ts"]
    effect_link_reads(files)[0].map(&.path).should eq(["/a", "/b", "/a"])
  end
end

describe "Effect scan index" do
  it "uses the original path spelling returned by the scan and caches repeated resolutions" do
    files = effect_link_groups
    contracts = files.to_h { |path, source| {path, Noir::TSContractExtractor.effect_file(source, path)} }
    index = files.keys.to_h { |path| {File.expand_path(path), path} }
    probes = Hash(String, Int32).new(0)
    registered = ->(path : String) do
      probes[path] += 1
      index[path]?
    end
    Noir::TSContractExtractor::EffectProject.new([] of String, contracts, ->(path : String) { files[path] }, registered: registered)
    contracts["groups/a.ts"].finish.map(&.path).should eq(["/v1/a"])
    contracts["groups/b.ts"].finish.map(&.path).should eq(["/v1/b"])
    probes[File.expand_path("groups/index.ts")].should eq(1)
    probes[File.expand_path("groups/a.ts")].should eq(1)
    probes[File.expand_path("groups/not-a-file.ts")].should eq(0)
  end

  it "does not resolve an excluded star through the filesystem" do
    files = effect_link_groups
    files.delete("groups/b.ts")
    contracts = files.to_h { |path, source| {path, Noir::TSContractExtractor.effect_file(source, path)} }
    index = files.keys.to_h { |path| {File.expand_path(path), path} }
    Noir::TSContractExtractor::EffectProject.new([] of String, contracts, ->(path : String) { files[path] },
      registered: ->(path : String) { index[path]? })
    contracts["groups/a.ts"].finish.map(&.path).should eq(["/a"])
  end

  it "does not treat a default function name as a conflicting named export" do
    files = effect_link_groups
    files["groups/b.ts"] += "; export default function A() {}"
    routes, _ = effect_link_reads(files)
    routes.map(&.path).should eq(["/v1/a", "/v1/b"])
  end
end
