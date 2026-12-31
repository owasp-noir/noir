# Build unchanged in both revisions with --release --no-debug.
# Compare fresh processes on an idle machine; JSON lines report median time,
# GC allocated bytes and exact semantic counts. RSS is a separate OS measure.
require "../src/miniparsers/php_route_extractor"
require "../src/miniparsers/php_input"
require "../src/miniparsers/php_json_body"
require "../src/miniparsers/php_names"
require "../src/miniparsers/php_callee_extractor"
require "json"
require "../spec/support/php_accuracy_corpus"

class PhpRoundBenchInput
  include Noir::PhpInput

  def count(source : String) : Int32
    lexer = Noir::PhpLexer.new(source, php_mode: true)
    result = 0
    each_superglobal_read(source, lexer) { |_, _| result += 1 }
    result
  end
end

trials = (ENV["NOIR_PHP_BENCH_TRIALS"]? || "7").to_i
size = (ENV["NOIR_PHP_BENCH_SIZE"]? || "1000").to_i
raise "positive trials and size required" unless trials > 0 && size > 0
routes = "<?php\n" + String.build { |io| size.times { |i| io << "$app->get('/items/#{i}', fn($r) => $r);\n" } }
plain = "<?php\n" + String.build { |io| size.times { |i| io << "$local_#{i} = #{i};\n" } }
inputs = String.build { |io| size.times { |i| io << "echo $_GET['key_#{i}'];\n" } }
filtered = String.build { |io| size.times { |i| io << "filter_input(INPUT_GET, 'key_#{i}');\n" } }
callees = String.build { |io| size.times { |i| io << "// note #{i}\nService::run($req->getQueryParams());\n" } }
imports = "<?php\n" + String.build { |io| size.times { |i| io << "use App\\Controller#{i};\n" } }
json = "$data = json_decode(file_get_contents('php://input'));\n" + String.build { |io| size.times { |i| io << "echo $data->key_#{i};\n" } }
benchmarks = {
  "routes"     => {size, -> { Noir::PhpRouteExtractor.new(routes).routes(nil, ["GET"], 32).size }},
  "no_imports" => {0, -> { Noir::PhpNames.imports(plain).size }},
  "imports"    => {size, -> { Noir::PhpNames.imports(imports).size }},
  "inputs"     => {size, -> { PhpRoundBenchInput.new.count(inputs) }},
  "filters"    => {size, -> { PhpRoundBenchInput.new.count(filtered) }},
  "callees"    => {size * 2, -> { Noir::PhpCalleeExtractor.callees_for_body(callees, "index.php", 1).size }},
  "json"       => {size, -> {
    parser = Noir::PhpBlockParser.new(json, php_mode: true)
    Noir::PhpJsonBody.new(parser).keys(json).size
  }},
}
benchmarks.each do |name, (expected, run)|
  run.call
  times = [] of Float64
  allocated = [] of UInt64
  trials.times do
    GC.collect
    before = GC.stats.total_bytes
    start = Time.instant
    count = run.call
    times << (Time.instant - start).total_milliseconds
    allocated << GC.stats.total_bytes - before
    raise "#{name}: #{count}, expected #{expected}" unless count == expected
  end
  puts({workload: name, size: size, trials: trials, semantic_count: expected,
        median_ms: times.sort[trials // 2], median_gc_bytes: allocated.sort[trials // 2]}.to_json)
end

true_positives = 0
false_positives = 0
false_negatives = 0
failures = [] of NamedTuple(label: String, extra: Array(String), missing: Array(String))
Noir::PhpAccuracyCorpus::CASES.each do |sample|
  actual = Noir::PhpAccuracyCorpus.actual(sample)
  expected = sample.expected
  extra = actual - expected
  missing = expected - actual
  true_positives += (actual & expected).size
  false_positives += extra.size
  false_negatives += missing.size
  failures << {label: sample.label, extra: extra, missing: missing} unless extra.empty? && missing.empty?
end
puts({workload: "labeled_regressions", cases: Noir::PhpAccuracyCorpus::CASES.size,
      tp: true_positives, fp: false_positives, fn: false_negatives, failures: failures}.to_json)
