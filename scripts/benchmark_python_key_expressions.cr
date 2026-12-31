# Compare this file unchanged on both revisions with identical compiler flags.
# Results count successful resolutions as well as elapsed time and allocation.
require "json"
require "../src/miniparsers/python_request_keys"

count = (ARGV[0]? || "10000").to_i
runs = (ARGV[1]? || "5").to_i
abort "count and runs must be positive" unless count > 0 && runs > 0
lookup = Noir::PythonRequestKeys::Lookup.new do |name|
  case name
  when "prefix" then "item"
  when "suffix" then "name"
  end
end

{
  "concat"    => Array.new(count, "prefix + '_' + suffix"),
  "join"      => Array.new(count, "'-'.join([prefix, suffix])"),
  "unknown"   => Array.new(count, "unknown(prefix)"),
  "reference" => Array.new(count, "prefix"),
  "unique"    => Array.new(count) { |i| "prefix + '_#{i}' + suffix" },
}.each do |mode, expressions|
  samples = Array.new(runs) do
    Noir::ExtractionResultCache.clear_all
    GC.collect
    before = GC.stats.total_bytes
    resolved = 0
    elapsed = Time.measure do
      expressions.each { |expression| resolved += 1 if Noir::PythonRequestKeys.resolve(expression, lookup) }
    end
    {milliseconds: elapsed.total_milliseconds, allocated_bytes: GC.stats.total_bytes - before, resolved: resolved}
  end
  puts({mode: mode, iterations: count, samples: samples}.to_json)
end
