# Run through scripts/compile_gate.sh; build with --release for comparisons.
# Pure analyzer workloads, with deterministic checksums and allocation totals.
require "../src/analyzer/engines/kotlin_engine"
require "../src/analyzer/engines/kotlin_constant_index"

private def measure_kotlin(label : String, iterations : Int32, & : -> Int32)
  GC.collect
  before = GC.stats.total_bytes
  checksum = 0_i64
  started = Time.monotonic
  iterations.times { checksum += yield }
  elapsed = (Time.monotonic - started).total_milliseconds
  allocated = GC.stats.total_bytes - before
  puts "#{label}: ms=#{elapsed.round(3)} allocated_bytes=#{allocated} checksum=#{checksum}"
end

iterations = (ARGV.first? || "1000").to_i
raise "iterations must be positive" unless iterations > 0
empty_index = Analyzer::Kotlin::ConstantIndex.new
empty_index.finalize
source = "package web\nimport io.ktor.server.routing.*\n" + (0...40).map { |i| "fun Route.route#{i}() { get(\"/items/#{i}\") {} }" }.join('\n')
measure_kotlin("empty_index", iterations) do
  empty_index.for_source("base", source, Hash(String, String).new).size
end

index = Analyzer::Kotlin::ConstantIndex.new
30.times do |i|
  constants = (0...40).to_h { |j| {"pkg#{i}.Paths.P#{j}", "/#{i}/#{j}"} }
  index.add_qualified("base", constants)
end
index.finalize
imports = (0...30).map { |i| "import pkg#{i}.*" }.join('\n')
references = (0...40).map { |i| "val path#{i} = Paths.P#{i}" }.join('\n')
import_source = "package web\n#{imports}\n#{references}"
measure_kotlin("conflicting_imports", iterations) do
  index.for_source("base", import_source, Hash(String, String).new).size
end

model_source = "package web\n// Korean model declaration: 사용자\ndata class User(val name: String)\nfun Route.api() { get(\"/users\") {} }"
measure_kotlin("source_roles", iterations) do
  roles = Analyzer::Kotlin::KotlinEngine.ktor_source_roles(model_source)
  (roles[0] ? 1 : 0) + (roles[1] ? 1 : 0) + (roles[2] ? 1 : 0)
end

lookalike_source = (0...100).map { |i| "val rerouting#{i} = true; fun OtherRoute.helper#{i}() {}" }.join('\n')
measure_kotlin("route_marker_lookalikes", iterations) do
  Analyzer::Kotlin::KotlinEngine.ktor_source_roles(lookalike_source)[1] ? 1 : 0
end
