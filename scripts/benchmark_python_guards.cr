# Alternate fresh release builds of this benchmark across revisions.
require "json"
require "../src/miniparsers/python_request_fields"

count = (ARGV[0]? || "500").to_i
runs = (ARGV[1]? || "7").to_i
abort "use 1 to 4000 guards and a positive run count" unless (1..4000).includes?(count) && runs > 0

# Pass "write" as the third argument to rebind one alias per guard.
write = ARGV[2]? == "write"
attrs = {"args" => "query"}
source = String.build do |io|
  io << "def handler(request):\n"
  count.times { |i| io << "    alias_#{i} = request.args\n" }
  count.times do |i|
    io << "    if enabled_#{i}:\n"
    io << "        active = alias_#{i}\n" if write
    receiver = write ? "active" : "alias_#{i}"
    io << "        #{receiver}.get('q_#{i}')\n"
  end
end

{"cold" => false, "warm" => true}.each do |mode, warm|
  samples = Array.new(runs) do
    Noir::ExtractionResultCache.clear_all
    Noir::PythonSourceIndex.parse(source) if warm
    GC.collect
    before = GC.stats
    fields = 0
    elapsed = Time.measure do
      fields = Noir::PythonRequestFields.extract(source, "request", attrs).size
    end
    abort "expected #{count} fields, got #{fields}" unless fields == count
    {milliseconds: elapsed.total_milliseconds, allocated_bytes: GC.stats.total_bytes - before.total_bytes, fields: fields}
  end
  puts({mode: mode, guards: count, samples: samples}.to_json)
end
