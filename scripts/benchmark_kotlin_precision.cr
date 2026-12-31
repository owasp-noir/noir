# Build this unchanged driver at both revisions through compile_gate.sh with
# --release --no-debug and the platform's normal linker flags.
require "../src/miniparsers/kotlin_ktor_route_extractor_ts"
require "../src/miniparsers/http4k_extractor_ts"
require "../src/analyzer/engines/kotlin_constant_index"

private def precision_measure(label : String, iterations : Int32, expected : Int32, & : -> Int32)
  raise "unexpected output for #{label}" unless yield == expected
  GC.collect
  before = GC.stats.total_bytes
  cpu = Process.times
  start = Time.monotonic
  checksum = 0_i64
  iterations.times do
    value = yield
    raise "changed output for #{label}" unless value == expected
    checksum += value
  end
  elapsed = (Time.monotonic - start).total_milliseconds
  finish = Process.times
  allocated = GC.stats.total_bytes - before
  cpu_ms = (finish.utime - cpu.utime + finish.stime - cpu.stime) * 1000
  puts "#{label}: ms=#{elapsed.round(3)} cpu_ms=#{cpu_ms.round(3)} allocated_bytes=#{allocated} checksum=#{checksum}"
end

iterations = (ARGV.first? || "200").to_i
raise "iterations must be positive" unless iterations.positive?
extractor = Noir::TreeSitterKotlinRouteExtractor
constants = Hash(String, String).new

{"mapping_literals" => %(@GetMapping("/live")),
 "mapping_arrays"   => %(@RequestMapping(path = ["/a", "/b"], method = [RequestMethod.GET, RequestMethod.HEAD]))}.each do |label, mapping|
  source = "@RestController class Api {\n" + (0...50).map { |i| "#{mapping}\nfun read#{i}() = \"ok\"" }.join('\n') + "\n}"
  expected = label == "mapping_literals" ? 50 : 200
  Noir::TreeSitter.parse_kotlin(source) do |root|
    precision_measure(label, iterations, expected) { extractor.extract_routes_from(root, source, constants, constants).size }
  end
end

index = Analyzer::Kotlin::ConstantIndex.new
20.times do |i|
  index.add_qualified("base", (0...20).to_h { |j| {"pkg#{i}.Paths.P#{j}", "/#{i}/#{j}"} })
end
index.finalize
unrelated = "package web\nimport io.ktor.server.routing.*\n" +
            (0...50).map { |i| %(fun read#{i}() = call.request.headers["X-#{i}"]) }.join('\n')
precision_measure("unrelated_imports", iterations * 10, 0) { index.for_source("base", unrelated, constants).size }
wildcards = (0...20).map { |i| "import pkg#{i}.*" }.join('\n') + "\nfun read() = Paths.P1"
precision_measure("conflicting_imports", iterations * 10, 0) { index.for_source("base", wildcards, constants).size }

model = "// 모델 " + "x" * 1024 + "\ndata class Payload(\n" +
        (0...50).map { |i| "val field#{i}: String" }.join(",\n") + "\n)"
expected_mask_size = model.size
precision_measure("comment_mask", iterations * 20, expected_mask_size) { Noir::KotlinSourceMask.visible(model).size }
plain = "/items/한글"
literal = %("#{plain}")
precision_measure("plain_strings", iterations * 100, plain.bytesize) do
  value = Noir::KotlinStringLiteral.value(literal) || raise "lost literal"
  value.bytesize
end

ktor = "fun Route.api() {\n" + (0...20).map do |i|
  %(get("/items/#{i}") { call.request.queryParameters["page"]; call.request.header("X-Key") })
end.join('\n') + "\n}"
precision_measure("ktor_handlers", iterations, 60) do
  Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(ktor).sum { |r| 1 + r.query_params.size + r.header_params.size }
end
http4k = "val app = routes(\n" + (0...20).map do |i|
  %("/items/#{i}" bind GET to { req: Request -> req.query("page"); req.header("X-Key"); Response(OK) })
end.join(",\n") + "\n)"
precision_measure("http4k_handlers", iterations, 60) do
  Noir::TreeSitterHttp4kExtractor.extract_routes(http4k).sum { |r| 1 + r.query_params.size + r.header_params.size }
end
