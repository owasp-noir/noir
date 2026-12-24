# Focused Ruby request-extractor benchmark. Compile with --release, then run
# the same binary several times on an idle machine for cross-revision results.
# This measures extractor time/GC allocation, not end-to-end scan time or RSS.
require "../src/miniparsers/ruby_request_extractor"
require "json"

handlers = (ENV["NOIR_RUBY_BENCH_HANDLERS"]? || "1000").to_i
trials = (ENV["NOIR_RUBY_BENCH_TRIALS"]? || "7").to_i
raise "handlers and trials must be positive" unless handlers > 0 && trials > 0

corpora = {
  "no_request_fields" => Array.new(handlers) { |i| "logger.info('handler #{i}'); " + ("result = service.call(:value)\n" * 25) },
  "request_fields"    => Array.new(handlers) { |i| "logger.info('handler #{i}'); params[:page]; cookies[:sid]; headers['Accept']; " + ("result = service.call(:value)\n" * 25) },
}

corpora.each do |name, sources|
  # Initialize the language parser before timing a cold result cache.
  Noir::RubyRequestExtractor.extract(sources.first)
  [false, true].each do |warm|
    times = [] of Float64
    allocations = [] of UInt64
    parameter_counts = [] of Int32
    trials.times do
      Noir::ExtractionResultCache.clear_all
      sources.each { |source| Noir::RubyRequestExtractor.extract(source) } if warm
      GC.collect
      allocated = GC.stats.total_bytes
      started = Time.monotonic
      count = sources.sum { |source| Noir::RubyRequestExtractor.extract(source).size }
      times << (Time.monotonic - started).total_milliseconds
      allocations << GC.stats.total_bytes - allocated
      parameter_counts << count
    end
    puts({
      workload: name, cache: warm ? "warm" : "cold", handlers: handlers, trials: trials,
      median_ms: times.sort[trials // 2], median_allocated_bytes: allocations.sort[trials // 2],
      parameter_counts: parameter_counts,
    }.to_json)
  end
end
