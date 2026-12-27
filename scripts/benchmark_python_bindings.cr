# Compile unchanged on both revisions with --release --no-debug, then run
# alternately. The counter must equal the requested number of lookups.
require "json"
require "../src/miniparsers/python_source_index"

count = (ARGV[0]? || "2000").to_i
runs = (ARGV[1]? || "7").to_i
abort "count and runs must be positive" unless count > 0 && runs > 0

source = String.build do |io|
  count.times do |i|
    io << "from package_#{i} import create as create_#{i}\n"
    io << "value_#{i} = create_#{i}()\n"
  end
end

samples = Array.new(runs) do
  Noir::ExtractionResultCache.clear_all
  index = Noir::PythonSourceIndex.parse(source)
  GC.collect
  before = GC.stats.total_bytes
  resolved = 0
  elapsed = Time.measure do
    count.times do |i|
      target = index.import_target("create_#{i}", nil, i * 2 + 1)
      raise "incorrect import at #{i}: #{target}" unless target == "package_#{i}.create"
      resolved += 1
    end
  end
  {milliseconds: elapsed.total_milliseconds, allocated_bytes: GC.stats.total_bytes - before, resolved: resolved}
end
puts({bindings: count, samples: samples}.to_json)
