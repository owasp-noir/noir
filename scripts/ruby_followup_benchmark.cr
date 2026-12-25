# Synthetic Ruby syntax-index and body-parser workloads. Compile with --release.
# Counts must agree across revisions; time and GC bytes are per measured pass.
require "../src/miniparsers/ruby_body_extractor"
require "json"

handlers = (ENV["NOIR_RUBY_BENCH_HANDLERS"]? || "500").to_i
trials = (ENV["NOIR_RUBY_BENCH_TRIALS"]? || "7").to_i
raise "handlers and trials must be positive" unless handlers > 0 && trials > 0

service = %q(service.call(:value, key: 'plain', other: ['a', 'b'], label: "Hello #{current_user}"))
plain = "item = service.call(:value)\n" * 20
corpora = {
  "source_index"   => Array.new(handlers) { |i| "get '/route/#{i}' do\n#{(service + "\n") * 20}end" },
  "body_fields"    => Array.new(handlers) { |i| "logger.info('handler #{i}'); raw = request.body.read; data = JSON.parse(raw); data[:title]; data.fetch('name');\n#{plain}" },
  "body_no_fields" => Array.new(handlers) { |i| "logger.info('handler #{i}'); data = Custom.parse(other);\n#{plain}" },
  "body_no_hint"   => Array.new(handlers) { |i| "logger.info('handler #{i}');\n#{plain}" },
}

corpora.each do |name, sources|
  extract = ->(source : String) do
    name == "source_index" ? Noir::RubySourceIndex.parse(source).calls.size : Noir::RubyBodyExtractor.extract(source).size
  end
  expected = handlers * (name == "source_index" ? 21 : name == "body_fields" ? 2 : 0)
  sources.each { |source| extract.call(source) }
  [false, true].each do |warm|
    times = [] of Float64
    allocations = [] of UInt64
    counts = [] of Int32
    trials.times do
      Noir::ExtractionResultCache.clear_all
      sources.each { |source| extract.call(source) } if warm
      GC.collect
      allocated = GC.stats.total_bytes
      started = Time.monotonic
      count = sources.sum { |source| extract.call(source) }
      times << (Time.monotonic - started).total_milliseconds
      allocations << GC.stats.total_bytes - allocated
      raise "unexpected semantic count: #{count}, expected #{expected}" unless count == expected
      counts << count
    end
    puts({
      workload: name, cache: warm ? "warm" : "cold", handlers: handlers, trials: trials,
      median_ms: times.sort[trials // 2], median_allocated_bytes: allocations.sort[trials // 2],
      semantic_counts: counts,
    }.to_json)
  end
end
