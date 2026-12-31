# Reproduce with: crystal run --release scripts/benchmarks/crystal_analyzer.cr
# Copy this workload into a baseline worktree to compare identical builds.
require "json"
require "set"
require "../../src/miniparsers/crystal_source_index"

private def measure(name : String, iterations : Int32, & : -> Int32)
  3.times { yield }
  3.times do
    GC.collect
    allocated = GC.stats.total_bytes
    checksum = 0
    elapsed = Time.measure { iterations.times { checksum += yield } }
    bytes = GC.stats.total_bytes - allocated
    puts({benchmark: name, iterations: iterations, milliseconds: elapsed.total_milliseconds,
          allocated_bytes: bytes, checksum: checksum}.to_json)
  end
end

names = ["get"]
[200, 400].each do |width|
  source = (1..width).map { |i| %(doc#{i} = %q{get "/ghost#{i}"}) }.join("; ") + %q(; get "/real")
  measure("dense_literals_#{width}", 30) do
    Noir::CrystalSourceIndex.literal_call(source, names).try(&.[1].bytesize) || 0
  end
end

source = (1..1000).map { |i| %(get "/r#{i}" do |env|\n  puts(1)\nend) }.join('\n')
measure("index_1000_routes", 20) { Noir::CrystalSourceIndex.new(source).lines.size }

measure("simple_literal", 10000) do
  Noir::CrystalSourceIndex.literal_call(%q(get "/users" do |env|), names).try(&.[1].bytesize) || 0
end
