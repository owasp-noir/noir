# Compile unchanged at both revisions with --release --no-debug. Parsing is
# outside the timed region so this measures handler scope traversal itself.
require "json"
require "../src/miniparsers/js_handler_request_fields"

runs = (ARGV[0]? || "7").to_i
abort "runs must be positive" unless runs > 0
groups = {"query" => :query, "headers" => :header, "state" => :cookie, "payload" => :body}
aliases = (0...100).map { |i| "const q#{i} = req.query;" }.join
{
  "empty"        => {"return true;", 1000},
  "direct"       => {"return req.query.page;", 1000},
  "blocks_100"   => {"#{aliases}#{"{ req.query.page; }" * 100}", 20},
  "closures_100" => {"#{aliases}#{"values.map(() => { return q99.page; });" * 100}", 20},
}.each do |name, (body, batch)|
  source = "function handler(req) { #{body} }"
  Noir::TreeSitter.parse_js_family(source, "handler.ts") do |root|
    handler = Noir::TreeSitter.first_named_child(root)
    fields = Noir::JSHandlerRequestFields.new(source, groups, handler).query_params
    10.times { Noir::JSHandlerRequestFields.new(source, groups, handler) }
    times = [] of Float64
    allocations = [] of UInt64
    runs.times do
      GC.collect
      before = GC.stats.total_bytes
      elapsed = Time.measure { batch.times { Noir::JSHandlerRequestFields.new(source, groups, handler) } }
      allocations << (GC.stats.total_bytes - before) // batch
      times << elapsed.total_microseconds / batch
    end
    puts({name: name, fields: fields, us: times.sort![runs // 2], allocated: allocations.sort![runs // 2]}.to_json)
  end
end
