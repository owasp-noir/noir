# Build unchanged on the baseline; add -D ruby_input_combined on the branch.
# Measure on an idle machine, alternating fresh baseline/branch processes.
require "../src/miniparsers/ruby_body_extractor"
require "json"

handlers = (ENV["NOIR_RUBY_BENCH_HANDLERS"]? || "500").to_i
trials = (ENV["NOIR_RUBY_BENCH_TRIALS"]? || "7").to_i
raise "handlers and trials must be positive" unless handlers > 0 && trials > 0

plain = "logger.info('no inputs'); service.call(:item)\n" * 12
wide = String.build do |io|
  1_000.times { |at| io << "local_#{at} = #{at}\n" }
  io << "params[:page]"
end
corpora = {
  "request"       => Array.new(handlers) { |i| "logger.info(#{i}); params[:page]; cookies.fetch(:sid); #{plain}" },
  "body"          => Array.new(handlers) { |i| "logger.info(#{i}); data = JSON.parse(request.body.read); data[:name]; data.fetch(:title); #{plain}" },
  "mixed"         => Array.new(handlers) { |i| "logger.info(#{i}); params[:page]; cookies.fetch(:sid); data = JSON.parse(request.body.read); data[:name]; data.fetch(:title); #{plain}" },
  "no_body"       => Array.new(handlers) { |i| "logger.info(#{i}); data = Custom.parse(other); #{plain}" },
  "wide"          => Array.new(Math.min(handlers, 100)) { |i| "logger.info(#{i}); #{wide}" },
  "wide_defaults" => Array.new(Math.min(handlers, 100)) { |i| "logger.info(#{i}); unused ||= external; #{wide}" },
}

corpora.each do |name, sources|
  extract = ->(source : String) do
    case name
    when "request", "wide", "wide_defaults"
      Noir::RubyRequestExtractor.extract(source).size
    when "mixed"
      {% if flag?(:ruby_input_combined) %}
        Noir::RubyRequestExtractor.extract(source, body_request: "request").size
      {% else %}
        Noir::RubyRequestExtractor.extract(source).size + Noir::RubyBodyExtractor.extract(source).size
      {% end %}
    else
      Noir::RubyBodyExtractor.extract(source).size
    end
  end
  expected = sources.size * (name == "mixed" ? 4 : name == "no_body" ? 0 : name.starts_with?("wide") ? 1 : 2)
  [false, true].each do |warm|
    times = [] of Float64
    allocations = [] of UInt64
    trials.times do
      Noir::ExtractionResultCache.clear_all
      sources.each { |source| extract.call(source) } if warm
      GC.collect
      allocated = GC.stats.total_bytes
      started = Time.monotonic
      count = sources.sum { |source| extract.call(source) }
      times << (Time.monotonic - started).total_milliseconds
      allocations << GC.stats.total_bytes - allocated
      raise "semantic count #{count}, expected #{expected}" unless count == expected
    end
    puts({workload: name, cache: warm ? "warm" : "cold", semantic_count: expected,
          median_ms: times.sort[trials // 2], median_gc_bytes: allocations.sort[trials // 2]}.to_json)
  end
end
