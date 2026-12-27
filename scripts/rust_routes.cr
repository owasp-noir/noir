# Build the same driver in both checkouts with scripts/compile_gate.sh
# crystal build --no-debug scripts/rust_routes.cr -o tmp/routes
# See rust_routes.py for the local source layout and comparison command.
require "../src/config_initializer"
require "../src/utils/utils"
require "../src/utils/http_symbols"
require "../src/analyzer/analyzers/rust/axum"
require "../src/analyzer/analyzers/rust/salvo"
require "../src/analyzer/analyzers/rust/rocket"
require "../src/analyzer/analyzers/rust/warp"

module Noir
  {% unless Noir.has_constant?("VERSION") %}
    VERSION = "BENCH"
  {% end %}
end

ARGV.each_slice(2) do |pair|
  kind, path = pair
  path = File.expand_path(path)
  base = File.directory?(path) ? path : File.dirname(path)
  files = File.directory?(path) ? Dir.glob("#{path}/**/*.rs").sort! : [path]
  raise "No Rust source in #{path}" if files.empty?
  CodeLocator.instance.clear_all
  files.each { |file| CodeLocator.instance.register_file(file, File.read(file)) }
  options = ConfigInitializer.new.default_options
  options["nolog"] = YAML::Any.new(true)
  options["base"] = YAML::Any.new([YAML::Any.new(base)])
  options["concurrency"] = YAML::Any.new("1")
  klass = case kind
          when "axum"   then Analyzer::Rust::Axum
          when "warp"   then Analyzer::Rust::Warp
          when "rocket" then Analyzer::Rust::Rocket
          when "salvo"  then Analyzer::Rust::Salvo
          else               raise "unknown framework"
          end
  GC.collect
  bytes = GC.stats.total_bytes
  eps = [] of Endpoint
  elapsed = Time.measure { eps = klass.new(options).analyze }.total_milliseconds
  allocated = GC.stats.total_bytes - bytes
  puts({
    path: path, files: files.size, ms: elapsed, bytes: allocated,
    endpoints: eps.map do |ep|
      {method: ep.method, path: ep.url, params: ep.params.map { |p| {p.name, p.param_type} }, handler: ep.handler.try(&.name)}
    end,
  }.to_json)
end
