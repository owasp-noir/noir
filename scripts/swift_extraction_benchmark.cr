# Focused workloads for Swift request fields, argument splitting and
# ArgumentParser property wrappers. Compile with --release --no-debug.
require "../src/miniparsers/swift_request_extractor"
require "json"

rules = {
  {0, "query", '['}         => "query",
  {0, "headers.first", '('} => "header",
  {0, "query.get", '('}     => "query",
}
sources = {
  "direct"     => (0...800).map { |i| %(let field#{i} = req.query["key#{i}"]) }.join('\n'),
  "typed"      => (0...400).map { |i| %(let page#{i} = req.query.get(Int.self, at: "page#{i}")\nlet h#{i} = req.headers.first(name: "X-Header-#{i}")) }.join('\n'),
  "arguments"  => (0...800).map { |i| %(router.get("item#{i}", use: handle#{i})) }.join('\n'),
  "properties" => (0...800).map { |i| %(@Option(name: .long) var option#{i}: String) }.join('\n'),
}

sources.each do |scenario, source|
  7.times do |trial|
    Noir::ExtractionResultCache.clear_all
    GC.collect
    before = GC.stats.total_bytes
    count = 0
    elapsed = Time.measure do
      count = case scenario
              when "arguments"
                Noir::SwiftSourceIndex.for(source).calls.sum(&.args.size)
              when "properties"
                Noir::SwiftSourceIndex.for(source).properties.size
              else
                Noir::SwiftRequestExtractor.extract(source, rules, ["req"]).size
              end
    end
    raise "Unexpected output in #{scenario}" unless count == (scenario == "arguments" ? 1600 : 800)
    puts({scenario: scenario, trial: trial, bytes: source.bytesize, count: count,
          ms: elapsed.total_milliseconds, allocated: GC.stats.total_bytes - before}.to_json)
  end
end
