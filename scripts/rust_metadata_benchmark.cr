# scripts/compile_gate.sh crystal build --release scripts/rust_metadata_benchmark.cr -o bin/rust_metadata_benchmark
# Allocation counts cover Crystal's GC, excluding Tree-sitter's native heap.
require "json"
require "../src/miniparsers/rust_struct_fields"
require "../src/miniparsers/rust_use_imports"
require "../src/miniparsers/rust_mcp_extractor"

plain = String.build do |output|
  80.times do |i|
    output << "pub struct Data#{i} { pub first_name: String, pub page_size: u32, pub r#type: String }\n"
  end
end
serde = plain.gsub("pub struct", "#[serde(rename_all = \"camelCase\")]\npub struct")
mcp = <<-RUST
  use rmcp::{tool, handler::server::wrapper::Parameters};
  #{serde}
  struct Server;
  impl Server {
  #{Array.new(40) { |i| "#[tool] fn tool#{i}(&self, params: Parameters<Data#{i}>) {}" }.join('\n')}
  }
  RUST

{"plain" => plain, "serde" => serde, "mcp" => mcp}.each do |name, source|
  samples = [] of Float64
  cpu_samples = [] of Float64
  allocations = [] of UInt64
  8.times do |sample|
    GC.collect
    before = GC.stats.total_bytes
    cpu_before = Process.times
    elapsed = Time.measure do
      100.times do
        if name == "mcp"
          result = Noir::RustMcpExtractor.extract(source)
          raise "incorrect MCP metadata" unless result.size == 40 && result.all? { |entry| entry.params == ["firstName", "pageSize", "type"] }
        else
          result = Noir::RustStructFields.parse(source)
          expected = name == "plain" ? ["first_name", "page_size", "type"] : ["firstName", "pageSize", "type"]
          raise "incorrect struct metadata" unless result.size == 80 && result.values.all? { |shape| shape.fields == expected }
        end
      end
    end
    cpu_after = Process.times
    allocated = GC.stats.total_bytes - before
    next if sample == 0
    samples << elapsed.total_milliseconds
    cpu_samples << (cpu_after.utime + cpu_after.stime - cpu_before.utime - cpu_before.stime) * 1000
    allocations << allocated
  end
  puts({workload: name, iterations: 100, median_ms: samples.sort[3], median_cpu_ms: cpu_samples.sort[3], median_allocated_bytes: allocations.sort[3]}.to_json)
end
