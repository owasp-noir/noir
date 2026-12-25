# scripts/compile_gate.sh crystal build --release scripts/go_statics_benchmark.cr -o bin/go_statics_benchmark
# Compare the calls used by Gin and Echo, including the cost of parsing Go.
require "json"
require "../src/miniparsers/go_route_extractor_ts"

alias Routes = Noir::TreeSitterGoRouteExtractor

{"gin" => %w[Static StaticFile StaticFileFS], "echo" => %w[Static File]}.each do |framework, methods|
  [0, 100, 350].each do |mounts|
    grouped = mounts == 350
    next if grouped && framework == "gin" # The old Gin reader dropped group prefixes.
    source = String.build do |io|
      io << "package main\nfunc register(r Router) {\n"
      500.times { |i| io << "r.GET(\"/item#{i}\", handle)\n" }
      io << "g := r.Group(\"/group\")\n" if grouped
      receiver = grouped ? "g" : "r"
      mounts.times { |i| io << "#{receiver}.Static(\"/assets#{i}\", \"public#{i}\")\n" }
      io << "}\n"
    end
    samples = [] of Float64
    allocations = [] of UInt64
    6.times do |iteration|
      GC.collect
      before = GC.stats.total_bytes
      elapsed = Time.measure do
        Noir::TreeSitter.with_go_tree(source) do
          routes = Routes.extract_routes(source, static_methods: methods, literal_join: framework == "echo")
          files = routes.compact_map(&.static_disk_path)
          if grouped
            paths = routes.select(&.static_disk_path).map(&.path)
            raise "wrong group" unless paths == Array.new(mounts) { |i| "/group/assets#{i}" }
          end
          raise "wrong routes" unless routes.count { |r| r.verb == "GET" } == 500
          raise "wrong mounts" unless files == Array.new(mounts) { |i| "public#{i}" }
        end
      end
      next if iteration == 0
      samples << elapsed.total_milliseconds
      allocations << GC.stats.total_bytes - before
    end
    puts({framework: framework, mounts: mounts, grouped: grouped, median_ms: samples.sort[2], median_allocated_bytes: allocations.sort[2]}.to_json)
  end
end
