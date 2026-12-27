# Focused Swift source-index benchmark, including one named handler lookup.
# Build with --release --no-debug and run on an idle machine. Passes=3 means
# one cold parse plus two further consumers of the same source. This measures
# parser time and GC allocation, not end-to-end scan time or peak RSS.
# Build older revisions with -Dswift_index_baseline to select their API.
require "../src/miniparsers/swift_source_index"
require "json"

trials = (ENV["NOIR_SWIFT_BENCH_TRIALS"]? || "7").to_i
raise "trials must be positive" unless trials > 0

registration = <<-SWIFT
  func selected(_ req: Request) -> Request { return req }
  func namedRoute(_ app: Application) { app.get("selected", use: selected) }
  SWIFT
sources = {
  "flat"            => (0...500).map { |i| %(func route#{i}(_ app: Application) { app.get("items#{i}", ":id") { req in let q = req.query["q"]; return Service.load(req) } }) }.join('\n') + "\n" + registration,
  "nested"          => "func routes(_ app: Application) { app.get(\"items\") { req in " + "wrap(" * 350 + "req" + ")" * 350 + " } }\n" + registration,
  "unused_handlers" => (0...400).map { |i| "func unused#{i}(_ req: Request) { " + (0...30).map { |j| "let value#{j} = req\n" }.join + " }\n" }.join + registration,
}

sources.each do |name, source|
  [1, 3].each do |passes|
    trials.times do |trial|
      Noir::ExtractionResultCache.clear_all
      GC.collect
      before = GC.stats.total_bytes
      count = 0
      elapsed = Time.measure do
        passes.times do
          index = {% if flag?(:swift_index_baseline) %}
                    Noir::SwiftSourceIndex.new(source)
                  {% else %}
                    Noir::SwiftSourceIndex.for(source)
                  {% end %}
          count = index.calls.size
          if index.responds_to?(:handler)
            if (handler = index.handler("selected")) && (open = handler.body)
              index.body(open)
            end
          else
            index.handlers["selected"]?
          end
        end
      end
      puts({scenario: name, passes: passes, trial: trial, bytes: source.bytesize,
            calls: count, ms: elapsed.total_milliseconds, allocated: GC.stats.total_bytes - before}.to_json)
    end
  end
end
