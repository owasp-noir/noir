require "json"
require "../src/miniparsers/ts_contract_extractor"

# Use the same input directories as evaluate_effect_projects.mjs. Build
# with -Dper_file on older revisions that have no project extractor.
private def count_routes(files : Hash(String, String))
  {% if flag?(:per_file) %}
    files.sum { |path, source| Noir::TSContractExtractor.effect(source, path).size }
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
    contracts.sum { |_, file| file.finish.size }
  {% end %}
end

abort "expected one or more contract directories" if ARGV.empty?
ARGV.each do |dir|
  files = Dir.glob(File.join(dir, "**", "{*.ts,package.json,tsconfig.build.json}")).sort.to_h { |path| {path, File.read(path)} }
  count = count_routes(files)
  abort "no routes in #{dir}" if count == 0
  times = [] of Float64
  bytes = [] of UInt64
  cpu = [] of Float64
  9.times do
    GC.collect
    total = GC.stats.total_bytes
    start = Time.instant
    before = Process.times
    raise "route count changed" unless count_routes(files) == count
    after = Process.times
    times << (Time.instant - start).total_milliseconds
    cpu << ((after.utime - before.utime) + (after.stime - before.stime)) * 1000
    bytes << GC.stats.total_bytes - total
  end
  puts({directory: dir, routes: count, median_ms: times.sort[4], median_cpu_ms: cpu.sort[4], median_bytes: bytes.sort[4]}.to_json)
end
