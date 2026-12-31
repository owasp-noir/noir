# Copy unchanged to the baseline and build both revisions with --release.
# Run fresh processes in alternating order with no concurrent compilation.
require "../src/miniparsers/ruby_request_extractor"
require "../src/miniparsers/ruby_route_extractor"
require "json"

handlers = (ENV["NOIR_RUBY_BENCH_HANDLERS"]? || "64").to_i
trials = (ENV["NOIR_RUBY_BENCH_TRIALS"]? || "5").to_i
raise "handlers and trials must be positive" unless handlers > 0 && trials > 0

wide = (0...1_000).join { |i| "local_#{i} = #{i}\n" }
workloads = {
  "mixed"      => {"params[:page]; cookies.fetch(:sid); JSON.parse(request.body.read)[:name]", %w[cookie:sid json:name query:page]},
  "branches"   => {"if flag; params[:page]; else; cookies[:sid]; end\n" * 100, %w[cookie:sid query:page]},
  "wide"       => {"#{wide}params[:page]", %w[query:page]},
  "duplicates" => {"params[:page]\n" * 1_000, %w[query:page]},
  "accessors"  => {"params.fetch(:page)\n" * 1_000, %w[query:page]},
  "no_inputs"  => {"logger.info('no input'); service.call(:item)\n" * 100, [] of String},
}

workloads.each do |name, (body, expected)|
  sources = Array.new(handlers) { |i| "logger.info(#{i}); #{body}" }
  [false, true].each do |warm|
    times = [] of Float64
    allocations = [] of UInt64
    trials.times do
      Noir::ExtractionResultCache.clear_all
      sources.each { |source| Noir::RubyRequestExtractor.extract_rack(source) } if warm
      GC.collect
      allocated = GC.stats.total_bytes
      started = Time.monotonic
      results = sources.map { |source| Noir::RubyRequestExtractor.extract_rack(source) }
      times << (Time.monotonic - started).total_milliseconds
      allocations << GC.stats.total_bytes - allocated
      results.each do |params|
        actual = params.map { |param| "#{param.type}:#{param.name}" }.sort!
        raise "#{name}: #{actual} != #{expected}" unless actual == expected
      end
    end
    puts({workload: name, cache: warm ? "warm" : "cold", handlers: handlers,
          median_ms: times.sort[trials // 2], median_gc_bytes: allocations.sort[trials // 2]}.to_json)
  end
end

source = String.build do |io|
  200.times do |i|
    io << "get('/item_#{i}') { params[:page]; service.call(:item); cookies.fetch(:sid) }\n"
  end
end
times = [] of Float64
allocations = [] of UInt64
trials.times do
  Noir::ExtractionResultCache.clear_all
  GC.collect
  allocated = GC.stats.total_bytes
  started = Time.monotonic
  index = Noir::RubySourceIndex.parse(source)
  times << (Time.monotonic - started).total_milliseconds
  allocations << GC.stats.total_bytes - allocated
  raise "index semantic count" unless index.calls.size == 600 && index.reads.size == 200
end
puts({workload: "source_index", cache: "cold", handlers: 200,
      median_ms: times.sort[trials // 2], median_gc_bytes: allocations.sort[trials // 2]}.to_json)
