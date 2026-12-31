# From the repository root, build with the same Crystal flags on both refs:
# scripts/compile_gate.sh crystal build scripts/go_path_calls_benchmark.cr \
#   --release --no-debug --link-flags=-Wl,--no-export-dynamic -o bin/go_path_calls_benchmark
require "json"
require "../src/miniparsers/go_route_extractor_ts"

sizes = ARGV.empty? ? [100, 400, 1000] : ARGV.map(&.to_i)
sizes.each do |size|
  raise "Size must be positive" unless size > 0
  source = String.build do |io|
    io << "package app\nimport \"strings\"\nimport \"path\"\nfunc setup() {\n"
    size.times { |i| io << "r.GET(path.Join(\"/api\", strings.ToLower(\"V1\"), \"items#{i}\"), h)\n" }
    io << "}\n"
  end
  expected = Array.new(size) { |i| "GET /api/v1/items#{i}" }
  warmup = Noir::TreeSitterGoRouteExtractor.extract_routes(source)
  raise "Wrong warmup routes" unless warmup.map { |route| "#{route.verb} #{route.path}" } == expected
  samples = [] of Float64
  allocations = [] of UInt64
  5.times do
    GC.collect
    before = GC.stats.total_bytes
    routes = [] of Noir::TreeSitterGoRouteExtractor::Route
    elapsed = Time.measure { routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source) }
    allocations << GC.stats.total_bytes - before
    samples << elapsed.total_milliseconds
    raise "Wrong measured routes" unless routes.map { |route| "#{route.verb} #{route.path}" } == expected
  end
  puts({routes: size, median_ms: samples.sort[2], median_allocated_bytes: allocations.sort[2]}.to_json)
end
