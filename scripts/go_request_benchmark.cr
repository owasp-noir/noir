# scripts/compile_gate.sh crystal build --release --no-debug scripts/go_request_benchmark.cr -o bin/go_request_benchmark
# Includes Go parsing; validates every reported key outside the timed region.
require "json"
require "../src/miniparsers/go_route_extractor_ts"
require "../src/miniparsers/go_request_param_extractor"

sizes = ARGV.empty? ? [100, 1000] : ARGV.map(&.to_i)
sizes.each do |size|
  %w[nested unique query_alias noise].each do |mode|
    expected = Set(Tuple(String, String)).new
    source = String.build do |io|
      io << "package app\nimport \"net/http\"\nfunc handler(w http.ResponseWriter, r *http.Request) {\n"
      io << "q := r.URL.Query()\n" if mode == "query_alias"
      size.times do |i|
        key = mode == "nested" ? "key" : "key#{i}"
        case mode
        when "query_alias"
          io << "q.Get(\"#{key}\")\n"
          expected << {key, "query"}
        when "noise"
          io << "sink(wrap(read(42)))\n"
        else
          io << "sink(wrap(r.Header.Get(\"X-#{key}\")), r.URL.Query().Get(\"#{key}\"))\n"
          expected << {"X-#{key}", "header"} << {key, "query"}
        end
      end
      if mode == "noise"
        io << "r.Header.Get(\"X-Only\")\n"
        expected << {"X-Only", "header"}
      end
      io << "}\n"
    end
    files = {"/app/handler.go" => source}
    bodies = Noir::GoCalleeExtractor::LazyPackageBodies.new(files)
    resolver = Noir::GoRequestParamExtractor::Resolver.new(bodies, files, {} of String => String)
    fn = bodies.functions_for("/app")["handler"]
    samples = [] of Float64
    allocations = [] of UInt64
    6.times do |iteration|
      GC.collect
      params = [] of Param
      before = GC.stats.total_bytes
      elapsed = Time.measure do
        params = Noir::GoRequestParamExtractor.params_for_body(fn, "GET", resolver)
      end
      allocated = GC.stats.total_bytes - before
      actual = params.map { |param| {param.name, param.param_type} }.to_set
      raise "incorrect parameters for #{mode}" unless params.size == expected.size && actual == expected
      next if iteration == 0
      samples << elapsed.total_milliseconds
      allocations << allocated
    end
    puts({mode: mode, reads: size, median_ms: samples.sort[2], median_allocated_bytes: allocations.sort[2]}.to_json)
  end
end
