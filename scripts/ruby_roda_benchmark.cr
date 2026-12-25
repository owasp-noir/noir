# Run the same release binary workload on each revision. Check complete route
# signatures so dropping work cannot improve the timings.
require "../src/miniparsers/roda_route_extractor"
require "json"

count = 100
width = 40
samples = 7
sources = Array.new(count) do |file|
  String.build do |io|
    io << "class App" << file << " < Roda\nroute do |req|\nreq.on 'api' do\nreq.on 'items', Integer do |id|\n"
    width.times { |n| io << "req.get('v" << n << "') { service.call(req.params[:page]) }\n" }
    io << "end\nend\nend\nend"
  end
end

[false, true].each do |warm|
  elapsed = [] of Float64
  bytes = [] of UInt64
  samples.times do
    Noir::ExtractionResultCache.clear_all
    sources.each { |source| Noir::RubySourceIndex.parse(source) } if warm
    GC.collect
    before = GC.stats.total_bytes
    started = Time.instant
    results = sources.map { |source| Noir::RodaRouteExtractor.extract(source) }
    elapsed << (Time.instant - started).total_milliseconds
    bytes << GC.stats.total_bytes - before
    results.each do |routes|
      raise "wrong route count" unless routes.size == width
      routes.each_with_index do |route, i|
        raise "wrong route" unless route.path == "/api/items/{id}/v#{i}" && route.method == "GET" &&
                                   route.params == ["id"] && route.handler.line == i + 5 && route.request == "req"
      end
    end
  end
  puts({warm_index: warm, routes: count * width, samples: samples,
        ms: elapsed.sort[samples // 2], gc_bytes: bytes.sort[samples // 2]}.to_json)
end
