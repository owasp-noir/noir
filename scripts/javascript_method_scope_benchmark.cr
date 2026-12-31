# Compile unchanged on both revisions with --release --no-debug.
require "json"
require "../src/miniparsers/js_request_method_scope"

runs = (ARGV[0]? || "9").to_i
abort "runs must be positive" unless runs > 0
{
  "literal_headers" => {"export default function handler(req) { #{"req.headers['x-id'];" * 100} }", 100},
  "constant_header" => {"const TOKEN = 'x-id'; export default function handler(req) { return req.headers[TOKEN]; }", 100},
}.each do |name, (source, batch)|
  10.times { Noir::JSRequestMethodScope.new(source, ["GET", "POST"]).sources("handler.ts") }
  times = [] of Float64
  allocations = [] of UInt64
  runs.times do
    GC.collect
    before = GC.stats.total_bytes
    elapsed = Time.measure { batch.times { Noir::JSRequestMethodScope.new(source, ["GET", "POST"]).sources("handler.ts") } }
    times << elapsed.total_microseconds / batch
    allocations << (GC.stats.total_bytes - before) // batch
  end
  puts({name: name, us: times.sort![runs // 2], allocated: allocations.sort![runs // 2]}.to_json)
end
