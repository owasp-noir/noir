# scripts/compile_gate.sh crystal build --release --no-debug scripts/go_binding_benchmark.cr -o bin/go_binding_benchmark
require "json"
require "../src/miniparsers/go_binding"

# Model many handlers decoding the same DTO or separate types in one package.
# Include first-use indexing and check the complete set of wire names.
count = ARGV.first?.try(&.to_i) || 500
raise "positive count required" unless count > 0
file = "/app/model.go"
%w[shared distinct embedded].each do |mode|
  expected = Array.new(32) { |i| "field_#{i}" }
  source = String.build do |io|
    io << "package app\n"
    (mode == "distinct" ? count : 1).times do |n|
      io << "type Model#{n} struct {\n"
      expected.each_with_index do |name, i|
        io << "Field#{i} string `json:\"#{name},omitempty\" form:\"#{name}\" binding:\"max=40\"`\n"
      end
      io << "}\n"
    end
    io << "type Inner struct { Model0 }\ntype Envelope struct { Inner }\n" if mode == "embedded"
  end
  destinations = Array.new(count) do |i|
    type = mode == "embedded" ? "Envelope" : (mode == "shared" ? "Model0" : "Model#{i}")
    Noir::GoBinding::Destination.new(type, file)
  end
  times = [] of Float64
  allocations = [] of UInt64
  6.times do |iteration|
    GC.collect
    results = [] of Array(Param)
    before = GC.stats.total_bytes
    elapsed = Time.measure do
      index = Noir::GoStructFields::Index.new({file => source}, {} of String => String)
      destinations.each { |dest| results << Noir::GoBinding.params("json", "POST", dest, index) }
    end
    allocated = GC.stats.total_bytes - before
    results.each do |params|
      raise "incorrect #{mode} parameters" unless params.map(&.name) == expected && params.all? { |p| p.param_type == "json" && p.schema.try(&.data_type) == "string" }
    end
    next if iteration == 0
    times << elapsed.total_milliseconds
    allocations << allocated
  end
  puts({mode: mode, count: count, median_ms: times.sort[2], median_allocated_bytes: allocations.sort[2]}.to_json)
end
