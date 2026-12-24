# Compare shared request-field extraction across revisions. Compile each
# revision with the same Crystal flags, then run the binaries alternately:
#
# scripts/compile_gate.sh crystal build scripts/benchmark_python_request_fields.cr \
#   --release -o tmp/request_fields_bench --link-flags=-Wl,--no-export-dynamic
# tmp/request_fields_bench 2000 5
require "json"
require "../src/miniparsers/python_request_fields"

count = (ARGV[0]? || "2000").to_i
runs = (ARGV[1]? || "5").to_i
abort "count must be between 1 and 4000; runs must be positive" unless (1..4000).includes?(count) && runs > 0

attributes = {"args" => "query", "headers" => "header", "json()" => "json"}
sources = Array.new(count) do |i|
  <<-PYTHON
    async def handler_#{i}(request):
        query = request.args
        data = await request.json()
        return query.get("q_#{i}"), request.headers.get("X-Token"), data["name"]
    PYTHON
end

{"cold" => false, "warm" => true}.each do |mode, warm|
  samples = Array.new(runs) do
    Noir::ExtractionResultCache.clear_all
    sources.each { |source| Noir::PythonSourceIndex.parse(source) } if warm
    GC.collect
    before = GC.stats
    fields = 0
    elapsed = Time.measure do
      sources.each do |source|
        fields += Noir::PythonRequestFields.extract(source, "request", attributes).size
      end
    end
    {milliseconds: elapsed.total_milliseconds, allocated_bytes: GC.stats.total_bytes - before.total_bytes, fields: fields}
  end
  puts({mode: mode, handlers: count, samples: samples}.to_json)
end
