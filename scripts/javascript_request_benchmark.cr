require "json"
require "../src/config_initializer"
require "../src/miniparsers/js_route_extractor"

# Copy this file unchanged to the baseline. Include endpoint construction,
# field deduplication and tags, with the same inputs and GC on both sides.
private def request_fields(source)
  endpoint = Endpoint.new("/items", "POST")
  extractor = Noir::JSRouteExtractor
  if extractor.responds_to?(:extract_request_params)
    extractor.extract_request_params(source, endpoint)
  else
    extractor.extract_body_params(source, endpoint)
    extractor.extract_query_params(source, endpoint)
    extractor.extract_header_params(source, endpoint)
    extractor.extract_cookie_params(source, endpoint)
    extractor.extract_path_params(source, endpoint)
  end
  endpoint.params
end

runs = (ARGV[0]? || "11").to_i
abort "expected positive runs" unless runs > 0
{
  "empty"       => {"(req, res) => res.json({ ok: true })", 2000},
  "direct"      => {"(req, res) => res.send(req.query.page)", 2000},
  "mixed"       => {"(req, res) => res.json([req.body.name, req.query.page, req.get('X-ID'), req.cookies.sid, req.params.id])", 2000},
  "bindings"    => {"({ body, headers: h, query: { page } }, res) => { const { title } = body; res.send([title, h['x-id'], page]); }", 1000},
  "aliases"     => {"(req, res) => { const q = req.query; const b = req.body || {}; res.json([q.page, q.limit, b.title]); }", 1000},
  "objects_100" => {"(req, res) => { #{"f({x: 1}); " * 100}res.send(req.query.page); }", 100},
  "objects_200" => {"(req, res) => { #{"f({x: 1}); " * 200}res.send(req.query.page); }", 100},
}.each do |name, (source, batch)|
  fields = request_fields(source).map { |p| {p.name, p.param_type} }.sort!
  20.times { request_fields(source) }
  times = [] of Float64
  allocations = [] of UInt64
  runs.times do
    GC.collect
    before = GC.stats.total_bytes
    elapsed = Time.measure { batch.times { request_fields(source) } }
    allocations << (GC.stats.total_bytes - before) // batch
    times << elapsed.total_microseconds / batch
  end
  puts({name: name, fields: fields, us: times.sort![runs // 2], allocated: allocations.sort![runs // 2]}.to_json)
end
