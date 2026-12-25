# scripts/compile_gate.sh crystal build --release scripts/go_context_benchmark.cr -o bin/go_context_benchmark
# Time the adapter's request readers and endpoint attribution on a shared handler.
require "json"
require "../src/miniparsers/go_context_reads"

[:gin, :echo].each do |framework|
  [1, 32].each do |routes|
    lines = ["func list(c Context) {"]
    100.times do |i|
      lines << "  process(#{i})"
      lines << (framework == :gin ? "  c.Query(\"page#{i % 20}\")" : "  c.QueryParam(\"page#{i % 20}\")")
      request = framework == :gin ? "c.Request" : "c.Request()"
      lines << "  #{request}.Header.Get(\"X-ID\")"
      lines << "  c.Cookie(\"session\")"
    end
    lines << "}"
    expected = Array.new(20) { |i| {"page#{i}", "query"} }
    expected.concat([{"X-ID", "header"}, {"session", "cookie"}]).sort!
    endpoints = Array.new(routes) { |i| Endpoint.new("/items#{i}", "GET") }
    samples = [] of Float64
    allocations = [] of UInt64
    6.times do |iteration|
      endpoints.each(&.params.clear)
      GC.collect
      before = GC.stats.total_bytes
      elapsed = Time.measure do
        Noir::GoContextReads.apply(lines, endpoints, framework)
      end
      allocated = GC.stats.total_bytes - before
      endpoints.each do |ep|
        raise "incorrect parameters" unless ep.params.map { |p| {p.name, p.request_type} }.sort! == expected
      end
      next if iteration == 0
      samples << elapsed.total_milliseconds
      allocations << allocated
    end
    puts({framework: framework, routes: routes, median_ms: samples.sort[2], median_allocated_bytes: allocations.sort[2]}.to_json)
  end
end
