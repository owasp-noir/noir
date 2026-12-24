require "json"
require "../src/minilexers/js_lexer"

# Build both revisions with --release --no-debug and compare on one machine.
# This isolates lexer time and allocated bytes from compilation and file I/O.
# Pass `11 --no-gc` to isolate lexing from collector pauses; allocation
# counters are reported in both modes.
@[NoInline]
private def lexer_benchmark_tokens(source : String) : Int32
  Noir::JSLexer.new(source).tokenize.size
end

iterations = (ARGV[0]? || "7").to_i
raise "iterations must be positive" unless iterations > 0
disable_gc = ARGV.includes?("--no-gc")

sources = {
  "ascii_routes"   => String.build { |io| 3000.times { |i| io << "app.get('/items/#{i}', (req, res) => res.json(req.query.q));\n" } },
  "unicode_routes" => String.build { |io| 3000.times { |i| io << "app.get('/항목/#{i}', (req, res) => res.json(req.query.q));\n" } },
  "escaped_routes" => String.build { |io| 3000.times { |i| io << "app.get('/items/#{i}/it\\'s', (req, res) => res.json(req.query.q));\n" } },
  "long_string"    => "const text = '" + "abcdefghij" * 100_000 + "';",
  "long_template"  => "const text = `" + "abcdefghij" * 100_000 + "`;",
}

# Warm the full matrix before measuring so early cases do not inherit a
# smaller GC heap. Keep lexer instances out of the sampling frame.
sources.each_value { |source| 3.times { lexer_benchmark_tokens(source) } }

sources.each do |name, source|
  samples = [] of Float64
  heaps = [] of UInt64
  allocated = 0_u64
  collections = 0_u64
  tokens = 0
  iterations.times do
    GC.collect
    stats = GC.prof_stats
    before = GC.stats.total_bytes
    elapsed = begin
      GC.disable if disable_gc
      Time.measure { tokens = lexer_benchmark_tokens(source) }
    ensure
      GC.enable if disable_gc
    end
    allocated += GC.stats.total_bytes - before
    collections += GC.prof_stats.gc_no - stats.gc_no
    heaps << stats.heap_size
    samples << elapsed.total_milliseconds
  end
  samples.sort!
  heaps.sort!
  puts({workload: name, source_bytes: source.bytesize, tokens: tokens,
        median_ms: samples[samples.size // 2], allocated_bytes: allocated // iterations,
        collections: collections, heap_before: heaps[heaps.size // 2], gc_disabled: disable_gc}.to_json)
end
