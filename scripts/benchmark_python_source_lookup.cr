# Measure allocation and time when route handlers alternate between modules.
# Build each revision with identical flags, then alternate the binaries:
#
# scripts/compile_gate.sh crystal build scripts/benchmark_python_source_lookup.cr \
#   --release -o tmp/python_lookup_bench --link-flags=-Wl,--no-export-dynamic
# tmp/python_lookup_bench 2000 4000 5
require "json"
require "../src/config_initializer"
require "../src/analyzer/engines/python_engine"

class PythonSourceLookupBenchmark < Analyzer::Python::PythonEngine
  def syntax(lines : Array(String))
    python_syntax(lines)
  end
end

handlers = (ARGV[0]? || "2000").to_i
lookups = (ARGV[1]? || "4000").to_i
runs = (ARGV[2]? || "5").to_i
abort "handlers, lookups and runs must be positive" unless handlers > 0 && lookups > 0 && runs > 0

sources = Array.new(2) do |module_id|
  String.build do |io|
    handlers.times do |i|
      io << "def handler_#{module_id}_#{i}(request):\n    return request.args.get(\"q_#{i}\")\n\n"
    end
  end.lines
end
options = ConfigInitializer.new.default_options
options["nolog"] = YAML::Any.new(true)

samples = Array.new(runs) do
  analyzer = PythonSourceLookupBenchmark.new(options)
  sources.each { |source| analyzer.syntax(source) }
  GC.collect
  before = GC.stats
  count = 0
  elapsed = Time.measure do
    lookups.times { |i| count += analyzer.syntax(sources[i % 2]).functions.size }
  end
  {milliseconds: elapsed.total_milliseconds, allocated_bytes: GC.stats.total_bytes - before.total_bytes, functions: count}
end
puts({handlers_per_module: handlers, lookups: lookups, samples: samples}.to_json)
