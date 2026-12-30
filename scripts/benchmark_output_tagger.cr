# Compare the same workload at both revisions using a release binary.
# For example, build with --release --no-debug, then run
#   tmp/output_tagger_bench bake-query-256 1000 1
# or
#   tmp/output_tagger_bench tag-export 10000 1
# JSON records contain the output fingerprint, time and GC allocation delta.
require "../src/models/output_builder"
require "../src/tagger/rule_tagger"
require "digest/sha256"

options = {
  "color" => YAML::Any.new(false), "debug" => YAML::Any.new(false),
  "verbose" => YAML::Any.new(false), "nolog" => YAML::Any.new(true),
  "output" => YAML::Any.new(""),
}
name = ARGV[0]? || "bake-query-32"
iterations = (ARGV[1]? || "1000").to_i
abort "iterations must be positive" unless iterations > 0
seed = ARGV[2]?.try(&.to_i) || 0
builder = OutputBuilder.new(options)
params = [] of Param
url = "/api/café/:id?"
work = -> { 0 }

if name.starts_with?("bake-")
  kind, count = name[5..].split('-', 2)
  count.to_i.times do |i|
    type = kind == "mixed" ? %w[query form header cookie path json][i % 6] : kind
    param = Param.new("key_#{i}", i.even? ? "value #{seed} / + & 한글 #{i}" : "", type)
    param.add_tag(Tag.new("label_#{i % 3}", "example", "test")) if i % 7 == 0
    params << param
  end
  url += "?fixed=one" if seed.odd?
  work = -> {
    result = builder.bake_endpoint(url, params)
    result[:url].bytesize + result[:body].bytesize + result[:tags].size
  }
  signature = Digest::SHA256.hexdigest(builder.bake_endpoint(url, params).to_json)
else
  count = 64
  count.times do |i|
    matching = case name
               when "tag-first", "tag-export" then i == 0
               when "tag-last"                then i == count - 1
               when "tag-min"                 then i < 3
               else                                false
               end
    params << Param.new(matching ? "format" : "field_#{i}", matching ? "csv" : "", "query")
  end
  condition = case name
              when "tag-at-least"
                {"at_least" => {"count" => 2, "of" => [
                  {"method" => "GET"}, {"protocol" => "http"},
                  *Array.new(14) { {"param" => {"name" => "format"}} },
                ]}}.to_yaml
              when "tag-min" then "{param: {name: format, value_contains: csv, min: 3}}"
              else                "{param: {name: format, value_contains: csv}}"
              end
  matcher = NoirTagRules.compile(YAML.parse(condition), "benchmark")
  endpoint = Endpoint.new("/api/items/#{seed}", "GET", params)
  if name == "tag-export"
    rule = NoirTagRules.find("export") || raise "missing export rule"
    tagger = RuleTagger.new(options, rule)
    endpoints = [endpoint]
    work = -> {
      endpoint.tags.clear
      tagger.perform(endpoints)
      endpoint.tags.size
    }
    tagger.perform(endpoints)
    signature = Digest::SHA256.hexdigest(endpoint.tags.to_json)
  else
    work = -> { matcher.call(endpoint) ? 1 : 0 }
    signature = matcher.call(endpoint).to_s
  end
end

10.times { work.call }
GC.collect
allocated = GC.stats.total_bytes
started = Time.monotonic
check = 0_i64
iterations.times { check += work.call }
elapsed = Time.monotonic - started
bytes = GC.stats.total_bytes - allocated
puts({name: name, iterations: iterations, seed: seed, wall_ms: elapsed.total_milliseconds,
      allocated_bytes: bytes, checksum: check, signature: signature}.to_json)
