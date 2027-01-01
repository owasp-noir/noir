# Build with scripts/compile_gate.sh crystal build scripts/output_builder_benchmark.cr \
#   --release --no-debug --link-flags=-Wl,--no-export-dynamic -o bin/output_bench
# Run bin/output_bench [rows] [odd trial count] [format ...] on each revision.
require "digest/crc32"
require "../src/output_builder/common"
require "../src/output_builder/json"
require "../src/output_builder/jsonl"
require "../src/output_builder/yaml"
require "../src/output_builder/toml"
require "../src/output_builder/markdown_table"
require "../src/output_builder/html"

# Check the rendered bytes without keeping a second copy of the report.
private class BenchmarkSink < IO
  getter bytes = 0_i64
  getter writes = 0
  getter checksum = Digest::CRC32.initial

  def write(slice : Bytes) : Nil
    @bytes += slice.size
    @writes += 1
    @checksum = Digest::CRC32.update(slice, @checksum)
  end

  def read(slice : Bytes) : NoReturn
    raise IO::Error.new("Write only")
  end
end

private def measure(name, builder : T, entries, trials) forall T
  builder.io = warmup = BenchmarkSink.new
  builder.print(entries)
  raise "Empty #{name} output" if warmup.bytes.zero?
  times = [] of Float64
  allocations = [] of UInt64
  trials.times do
    builder.io = sink = BenchmarkSink.new
    GC.collect
    before = GC.stats.total_bytes
    elapsed = Time.measure { builder.print(entries) }
    allocations << GC.stats.total_bytes - before
    times << elapsed.total_milliseconds
    raise "Inconsistent #{name} output" unless sink.bytes == warmup.bytes && sink.checksum == warmup.checksum
  end
  puts({format: name, rows: entries.size, bytes: warmup.bytes, crc32: warmup.checksum, writes: warmup.writes,
        ms: times.sort![trials // 2], allocated: allocations.sort![trials // 2]}.to_json)
end

rows = (ARGV.shift? || "2000").to_i
trials = (ARGV.shift? || "7").to_i
raise "Expected positive rows and a positive odd trial count" unless rows.positive? && trials.positive? && trials.odd?

options = {
  "debug"        => YAML::Any.new(false),
  "verbose"      => YAML::Any.new(false),
  "color"        => YAML::Any.new(false),
  "nolog"        => YAML::Any.new(true),
  "output"       => YAML::Any.new(""),
  "include_path" => YAML::Any.new(true),
}
entries = Array.new(rows) do |i|
  details = Details.new(PathInfo.new("src/group_#{i % 8}/items.cr", i + 1))
  details.project = "group_#{i % 8}"
  item = Endpoint.new("/group#{i % 8}/café/items/#{i}", i.even? ? "GET" : "POST", details)
  item.push_param(Param.new("page", i.to_s, "query"))
  item.push_param(Param.new("locale", "한글", "query"))
  if i % 4 == 0
    item.push_param(Param.new("a|b`c", "line\n\"two\" & <three>", "form"))
    item.metadata = {"a.b" => "x\ty"}
  end
  item
end

formats = ARGV.empty? ? %w[plain json jsonl yaml toml markdown-table html] : ARGV
formats.each do |name|
  case name
  when "plain"          then measure(name, OutputBuilderCommon.new(options), entries, trials)
  when "json"           then measure(name, OutputBuilderJson.new(options), entries, trials)
  when "jsonl"          then measure(name, OutputBuilderJsonl.new(options), entries, trials)
  when "yaml"           then measure(name, OutputBuilderYaml.new(options), entries, trials)
  when "toml"           then measure(name, OutputBuilderToml.new(options), entries, trials)
  when "markdown-table" then measure(name, OutputBuilderMarkdownTable.new(options), entries, trials)
  when "html"           then measure(name, OutputBuilderHtml.new(options), entries, trials)
  else                       raise "Unknown format #{name}"
  end
end
