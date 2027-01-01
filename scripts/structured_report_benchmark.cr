# scripts/compile_gate.sh crystal build scripts/structured_report_benchmark.cr \
#   --release --no-debug --link-flags=-Wl,--no-export-dynamic -o bin/report_bench
# bin/report_bench [endpoints] [odd trial count]
require "../src/output_builder/sqlite"
require "../src/output_builder/junit"
require "../src/output_builder/markdown_summary"

# Include file writes and commit in every timing. Prepare the input before
# measurement. GC.stats counts Crystal allocations only, not SQLite's heap.
private def measure_report(builder, entries, findings, path, trials)
  builder.analyzer_failures = [AnalyzerFailure.new("demo", "Example error")]
  times = [] of Float64
  allocations = [] of UInt64
  bytes = 0_i64
  File.open(File::NULL, "w") do |sink|
    builder.io = sink
    (trials + 1).times do |i|
      GC.collect
      before = GC.stats.total_bytes
      elapsed = Time.measure do
        builder.print(entries, findings)
        NoirOutputFiles.reset
      end
      allocated = GC.stats.total_bytes - before
      size = File.size(path)
      raise "Empty or inconsistent output" if size.zero? || (i > 0 && size != bytes)
      bytes = size
      next if i.zero? # warm up
      times << elapsed.total_milliseconds
      allocations << allocated
    end
  end
  puts({builder: builder.class.name, rows: entries.size, findings: findings.size,
        bytes: bytes, ms: times.sort![trials // 2], allocated: allocations.sort![trials // 2]}.to_json)
end

rows = (ARGV.shift? || "10000").to_i
trials = (ARGV.shift? || "7").to_i
raise "Expected positive rows and a positive odd trial count" unless rows.positive? && trials.positive? && trials.odd?

entries = Array.new(rows) do |i|
  details = Details.new(PathInfo.new("src/items.cr", i + 1))
  details.project = "demo"
  details.technology = "crystal"
  item = Endpoint.new("/items/#{i}", i.even? ? "GET" : "POST", details)
  item.push_param(Param.new("page", "", "query"))
  item.push_param(Param.new("locale", "", "query"))
  item.add_tag(Tag.new("demo", "", "example"))
  item
end
rule = PassiveScan.new(YAML.parse(%(id: example\ninfo: {name: 'Review & verify', severity: high})))
findings = Array.new(rows // 10) { |i| PassiveScanResult.new(rule, "src/items.cr", i + 1, "") }

file = File.tempfile(".report")
file.close
begin
  options = {
    "debug"        => YAML::Any.new(false),
    "verbose"      => YAML::Any.new(false),
    "color"        => YAML::Any.new(false),
    "nolog"        => YAML::Any.new(true),
    "output"       => YAML::Any.new(file.path),
    "include_path" => YAML::Any.new(true),
  }
  measure_report(OutputBuilderSqlite.new(options), entries, findings, file.path, trials)
  measure_report(OutputBuilderJunit.new(options), entries, findings, file.path, trials)
  measure_report(OutputBuilderMarkdownSummary.new(options), entries, findings, file.path, trials)
ensure
  NoirOutputFiles.reset
  File.delete?(file.path)
end
