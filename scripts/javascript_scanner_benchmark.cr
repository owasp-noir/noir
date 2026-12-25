require "json"
require "../src/minilexers/js_lexer"

# Run the same script on both revisions with --release --no-debug.
# Each operation returns a checksum of its output to catch truncated work.
private def measure_scan(name, source, iterations, &)
  3.times { yield source }
  times = [] of Float64
  allocations = [] of UInt64
  checksum = 0
  iterations.times do
    GC.collect
    before = GC.stats.total_bytes
    elapsed = Time.measure { checksum = yield source }
    allocations << GC.stats.total_bytes - before
    times << elapsed.total_milliseconds
  end
  puts({name: name, bytes: source.bytesize, result: checksum,
        ms: times.sort![iterations // 2], allocated: allocations.sort![iterations // 2]}.to_json)
end

iterations = (ARGV[0]? || "11").to_i
raise "expected positive iterations" unless iterations > 0
{"ascii" => "items", "unicode" => "항목", "comments" => "items/*note*/"}.each do |name, path|
  source = "('/#{path}', (req, res) => res.send(req.query.q)#{name == "comments" ? " /*ok*/" : ""})"
  measure_scan("arguments_#{name}", source, iterations) do |text|
    sum = 0
    10_000.times do
      args = Noir::JSLiteralScanner.extract_paren_content_at_byte(text, 1) || raise "missing arguments"
      sum += args.content.bytesize + args.end_pos
    end
    sum
  end
end

routes = "app.get('/items', (req, res) => res.send(`item ${req.query.q}`));\n" * 5000
nested = "`x${" * 400 + "value" + "}`" * 400
{"routes" => routes, "nested" => nested}.each do |name, source|
  measure_scan("mask_#{name}", source, iterations) do |text|
    Noir::JSLiteralScanner.blank_literals(text, preserve_template_expressions: true).count('e')
  end
end

patterns = "app.get(/[" + "abc" * 1000 + "]+/gi, handler);\n"
measure_scan("regex_routes", patterns * 300, iterations) do |text|
  Noir::JSLexer.new(text).tokenize.sum(&.value.bytesize)
end
