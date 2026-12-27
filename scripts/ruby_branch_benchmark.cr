# Run the same script on each revision with an empty extraction cache.
require "../src/miniparsers/ruby_request_extractor"
require "json"

trials = (ENV["NOIR_RUBY_BENCH_TRIALS"]? || "3").to_i
raise "trials must be positive" unless trials > 0
%w[plain defaults writes].each do |workload|
  [1_000, 2_000, 4_000].each do |n|
    source = String.build do |io|
      io << "unused ||= external\n" unless workload == "plain"
      n.times { |i| io << "local_#{i} = #{i}\n" }
      if workload == "writes"
        io << "fields = params\n"
        n.times { io << "fields = params if flag\n" }
        io << "fields[:real]"
      else
        n.times { |i| io << "work(#{i}) if flag\n" }
        io << "params[:real]"
      end
    end
    times = [] of Float64
    bytes = [] of UInt64
    trials.times do
      Noir::ExtractionResultCache.clear_all
      GC.collect
      allocated = GC.stats.total_bytes
      started = Time.instant
      fields = Noir::RubyRequestExtractor.extract(source)
      times << (Time.instant - started).total_milliseconds
      bytes << GC.stats.total_bytes - allocated
      raise "unexpected inputs" unless fields.size == 1 && fields.first.name == "real" && fields.first.type == "query"
    end
    puts({workload: workload, size: n, ms: times.sort[trials // 2], gc_bytes: bytes.sort[trials // 2]}.to_json)
  end
end
