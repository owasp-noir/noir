# Compile this unchanged at both revisions with --release --no-debug.
# Reports median time and allocated bytes per handler; no timing assertions.
require "json"
require "../src/miniparsers/js_request_fields"

runs = (ARGV[0]? || "7").to_i
abort "runs must be positive" unless runs > 0

{
  "empty"         => {"(req, res) => res.send('ok')", 2000},
  "direct"        => {"(req, res) => req.query.page", 2000},
  "mixed"         => {"(req, res) => [req.body.name, req.query.page, req.get('x-id'), req.cookies.sid, req.params.id]", 2000},
  "alias"         => {"(req, res) => { const q = req.query; return [q.page, q.limit]; }", 2000},
  "aliases_100"   => {"(req, res) => { const q = req.query; #{"work(value.field); " * 100}return q.page; }", 200},
  "aliases_200"   => {"(req, res) => { const q = req.query; #{"work(value.field); " * 200}return q.page; }", 200},
  "unicode"       => {"(req, res) => { /* 검색 */ const q = req.query; return [q.항목, req.headers['x-토큰']]; }", 1000},
  "duplicate_100" => {"(req, res) => [#{(["req.query.page"] * 100).join(',')}]", 200},
}.each do |name, (source, batch)|
  fields = Noir::JSRequestFields.new(source).map { |f| {f.type, f.name, f.unresolved} }.uniq!
  20.times { Noir::JSRequestFields.new(source) }
  times = [] of Float64
  allocations = [] of UInt64
  runs.times do
    GC.collect
    before = GC.stats.total_bytes
    elapsed = Time.measure { batch.times { Noir::JSRequestFields.new(source) } }
    allocations << (GC.stats.total_bytes - before) // batch
    times << elapsed.total_microseconds / batch
  end
  puts({name: name, fields: fields, us: times.sort![runs // 2], allocated: allocations.sort![runs // 2]}.to_json)
end
