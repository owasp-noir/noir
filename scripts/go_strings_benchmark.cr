# Run with a release compiler, from the repository root:
# scripts/compile_gate.sh crystal run --release scripts/go_strings_benchmark.cr
# The output covers only Go string extraction, including tree parsing.
require "json"
require "../src/miniparsers/go_route_extractor_ts"

sizes = ARGV.empty? ? [100, 800, 3200] : ARGV.map(&.to_i)
sizes.each do |size|
  [0, 1000].each do |noise|
    source = String.build do |io|
      io << "package main\n"
      size.times { |i| io << "const p#{i} = p#{i + 1}\n" }
      io << "const p#{size} = \"/ready\"\nfunc unrelated() {\n"
      noise.times { io << "sink(read(42))\n" }
      io << "}\n"
    end
    samples = [] of Float64
    allocations = [] of UInt64
    5.times do
      GC.collect
      before = GC.stats.total_bytes
      elapsed = Time.measure do
        values = Noir::TreeSitterGoRouteExtractor.extract_string_values(source)
        raise "Missing string values" unless values.size == size + 1 && values["p0"] == "/ready"
      end
      samples << elapsed.total_milliseconds
      allocations << GC.stats.total_bytes - before
    end
    puts({declarations: size + 1, unrelated_calls: noise, median_ms: samples.sort[2], median_allocated_bytes: allocations.sort[2]}.to_json)
  end
end
