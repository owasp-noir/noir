require "json"
require "../src/config_initializer"
require "../src/analyzer/analyzers/javascript/fastify"

# Run the same harness at both revisions. Keep registration and CLI startup
# outside the timer. Clear the locator and extractor caches between scans.
root = File.expand_path(ARGV[0]? || abort "expected a project directory")
runs = (ARGV[1]? || "11").to_i
abort "expected a directory and a positive sample count" unless Dir.exists?(root) && runs > 0
options = ConfigInitializer.default_options
options["base"] = YAML::Any.new([YAML::Any.new(root)])
options["nolog"] = YAML::Any.new(true)
files = {} of String => String
Dir.glob(File.join(root, "**", "*")).sort!.each do |path|
  next unless path.ends_with?("/package.json") || Analyzer::Javascript::JavascriptEngine::DEFAULT_EXTENSIONS.includes?(File.extname(path))
  files[path] = File.read(path) if File.file?(path)
end
abort "no source files" if files.empty?
locator = CodeLocator.instance
expected = nil
samples = [] of Float64
allocations = [] of UInt64
(runs + 1).times do |i|
  locator.clear_all
  Noir::ExtractionResultCache.clear_all
  files.each { |path, source| locator.register_file(path, source) }
  analyzer = Analyzer::Javascript::Fastify.new(options)
  GC.collect
  before = GC.stats.total_bytes
  start = Time.instant
  endpoints = analyzer.analyze
  elapsed = (Time.instant - start).total_milliseconds
  bytes = GC.stats.total_bytes - before
  rows = endpoints.map { |e| {e.method, e.url, e.params.map { |p| {p.name, p.param_type} }.sort!} }.sort!
  expected ||= rows
  abort "unstable route or parameter output" unless rows == expected
  next if i == 0
  samples << elapsed
  allocations << bytes
end
puts({files: files.size, rows: expected.try(&.size), runs: runs, median_ms: samples.sort[runs // 2], median_bytes: allocations.sort[runs // 2], ms: samples, bytes: allocations}.to_json)
