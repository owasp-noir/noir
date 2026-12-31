# Compile this unchanged on the baseline and candidate with --release --no-debug.
# Report medians with GC enabled; times and allocations are per extraction.
require "json"
require "../src/miniparsers/js_object_config_extractor"

runs = (ARGV[0]? || "9").to_i
abort "runs must be positive" unless runs > 0
noise = ->(count : Int32) {
  "const config = {" + (0...count).map { |i| "noise#{i}: { deep: { list: [{ value: 'one' }, { value: 'two' }] } }" }.join(',') + ", route: { method: 'GET', path: '/items' } };"
}
{
  "route"         => {"const route = { method: 'GET', path: '/items', handler };", 500},
  "unrelated_100" => {noise.call(100), 20},
  "unrelated_200" => {noise.call(200), 10},
}.each do |name, (source, batch)|
  keys = ["method", "path"]
  routes = Noir::JSObjectConfigExtractor.extract(source, keys, "config.ts").map { |config| {config.string("method"), config.string("path")} }
  10.times { Noir::JSObjectConfigExtractor.extract(source, keys, "config.ts") }
  times = [] of Float64
  allocations = [] of UInt64
  runs.times do
    GC.collect
    before = GC.stats.total_bytes
    elapsed = Time.measure { batch.times { Noir::JSObjectConfigExtractor.extract(source, keys, "config.ts") } }
    times << elapsed.total_microseconds / batch
    allocations << (GC.stats.total_bytes - before) // batch
  end
  puts({name: name, routes: routes, us: times.sort![runs // 2], allocated: allocations.sort![runs // 2]}.to_json)
end
