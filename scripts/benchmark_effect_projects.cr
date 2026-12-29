require "json"
require "../src/miniparsers/ts_contract_extractor"

# Use the same input directories as evaluate_effect_projects.mjs. Build
# with -Dper_file on older revisions that have no project extractor.
private def extract_routes(files : Hash(String, String))
  {% if flag?(:per_file) %}
    files.flat_map { |path, source| Noir::TSContractExtractor.effect(source, path) }
  {% else %}
    contracts = files.compact_map do |path, source|
      next unless source.includes?("HttpApiEndpoint") || (source.includes?("HttpApi") && source.includes?("add") && source.includes?("./"))
      {path, Noir::TSContractExtractor.effect_file(source, path)}
    end.to_h
    project = Noir::TSContractExtractor::EffectProject.new(files.keys, contracts, ->(path : String) { files[path] })
    project.requested.each do |path, names|
      next unless files[path].includes?("Schema")
      project.register(path, Noir::TSContractExtractor.effect_schema_exports(files[path], path, names))
    end
    contracts.flat_map { |_, file| file.finish }
  {% end %}
end

# Vary module fan-out independently of the five pinned runtime samples.
# No fixture generation or validation is included in the timed interval.
private def link_workload(layout, size)
  files = {} of String => String
  if layout.in?("named", "stars")
    names = Array.new(size) { |i| "G#{i}" }
    files["api.ts"] = "import {#{names.join(',')}} from './groups'; const api = HttpApi.make('api')" +
                      names.join { |name| ".add(#{name})" } + ".prefix('/api')"
    files["groups/index.ts"] = names.join("\n") do |name|
      "export " + (layout == "named" ? "{#{name}}" : "*") + " from './#{name}'"
    end
    names.each_with_index do |name, i|
      files["groups/#{name}.ts"] = "export const #{name} = HttpApiGroup.make('#{name}').add(HttpApiEndpoint.get('x', '/#{i}'))"
    end
  else
    provider = "./schema"
    if layout == "workspace"
      provider = "@app/model"
      files["app/package.json"] = %({"dependencies":{"@app/model":"workspace:*"}})
      files["model/package.json"] = %({"name":"@app/model","exports":{".":{"import":"./dist/index.js"}}})
      files["model/tsconfig.build.json"] = %({"compilerOptions":{"rootDir":"src","outDir":"dist"}})
      files["model/src/index.ts"] = "export * from './schema'"
      files["model/src/schema.ts"] = "export const Input = Schema.Struct({q: S})"
    else
      files["app/schema.ts"] = "export const Input = Schema.Struct({q: S})"
      (size * 100).times { |i| files["other/#{i}.ts"] = "const unused = 1" } if layout == "unrelated"
    end
    size.times do |i|
      path = layout == "workspace" ? "app/#{i}/api.ts" : "app/#{i}.ts"
      files[path] = "import { Input } from '#{provider}'; HttpApiEndpoint.get('x', '/api/#{i}', {query: Input})"
    end
  end
  files
end

private def measure(dir, files, expected = nil, query = false)
  count = extract_routes(files).size
  abort "no routes in #{dir}" if count == 0
  abort "incorrect route count in #{dir}" if expected && expected != count
  times = [] of Float64
  bytes = [] of UInt64
  cpu = [] of Float64
  9.times do
    GC.collect
    total = GC.stats.total_bytes
    start = Time.instant
    before = Process.times
    routes = extract_routes(files)
    after = Process.times
    times << (Time.instant - start).total_milliseconds
    cpu << ((after.utime - before.utime) + (after.stime - before.stime)) * 1000
    bytes << GC.stats.total_bytes - total
    raise "route count changed" unless routes.size == count
    next unless expected
    routes.each_with_index do |route, i|
      raise "wrong route" unless route.method == "GET" && route.path == "/api/#{i}"
      raise "wrong fields" unless query ? route.params == [{"q", "query"}] : route.params.empty?
    end
  end
  puts({directory: dir, routes: count, median_ms: times.sort[4], median_cpu_ms: cpu.sort[4], median_bytes: bytes.sort[4]}.to_json)
end

abort "expected --links or one or more contract directories" if ARGV.empty?
ARGV.each do |dir|
  if dir == "--links"
    {"named", "stars", "shared", "workspace", "unrelated"}.each do |layout|
      {2, 4, 8, 16, 32, 64}.each do |size|
        measure("#{layout}/#{size}", link_workload(layout, size), size, !layout.in?("named", "stars"))
      end
    end
  else
    files = Dir.glob(File.join(dir, "**", "{*.ts,package.json,tsconfig.build.json}")).sort.to_h { |path| {path, File.read(path)} }
    measure(dir, files)
  end
end
