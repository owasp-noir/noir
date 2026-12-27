# Run through scripts/compile_gate.sh; build with --release for comparisons.
# Pure analyzer workloads, with CPU/wall time, checksums and allocation totals.
require "../src/miniparsers/kotlin_ktor_route_extractor_ts"
require "../src/analyzer/engines/kotlin_engine"
require "../src/analyzer/engines/kotlin_constant_index"

private def measure_kotlin(label : String, iterations : Int32, & : -> Int32)
  GC.collect
  before = GC.stats.total_bytes
  checksum = 0_i64
  cpu_started = Process.times
  started = Time.monotonic
  iterations.times { checksum += yield }
  elapsed = (Time.monotonic - started).total_milliseconds
  allocated = GC.stats.total_bytes - before
  cpu_finished = Process.times
  cpu_ms = ((cpu_finished.utime - cpu_started.utime) + (cpu_finished.stime - cpu_started.stime)) * 1000
  puts "#{label}: ms=#{elapsed.round(3)} cpu_ms=#{cpu_ms.round(3)} allocated_bytes=#{allocated} checksum=#{checksum}"
end

iterations = (ARGV.first? || "1000").to_i
raise "iterations must be positive" unless iterations > 0
empty_index = Analyzer::Kotlin::ConstantIndex.new
empty_index.finalize
source = "package web\nimport io.ktor.server.routing.*\n" + (0...40).map { |i| "fun Route.route#{i}() { get(\"/items/#{i}\") {} }" }.join('\n')
measure_kotlin("empty_index", iterations) do
  empty_index.for_source("base", source, Hash(String, String).new).size
end

index = Analyzer::Kotlin::ConstantIndex.new
30.times do |i|
  constants = (0...40).to_h { |j| {"pkg#{i}.Paths.P#{j}", "/#{i}/#{j}"} }
  index.add_qualified("base", constants)
end
index.finalize
imports = (0...30).map { |i| "import pkg#{i}.*" }.join('\n')
references = (0...40).map { |i| "val path#{i} = Paths.P#{i}" }.join('\n')
import_source = "package web\n#{imports}\n#{references}"
measure_kotlin("conflicting_imports", iterations) do
  index.for_source("base", import_source, Hash(String, String).new).size
end

model_source = "package web\n// Korean model declaration: 사용자\ndata class User(val name: String)\nfun Route.api() { get(\"/users\") {} }"
measure_kotlin("source_roles", iterations) do
  roles = Analyzer::Kotlin::KotlinEngine.ktor_source_roles(model_source)
  (roles[0] ? 1 : 0) + (roles[1] ? 1 : 0) + (roles[2] ? 1 : 0)
end

lookalike_source = (0...100).map { |i| "val rerouting#{i} = true; fun OtherRoute.helper#{i}() {}" }.join('\n')
measure_kotlin("route_marker_lookalikes", iterations) do
  Analyzer::Kotlin::KotlinEngine.ktor_source_roles(lookalike_source)[1] ? 1 : 0
end

# Model-heavy files and request handlers exercise the mask and AST walk
# separately. The handler checksum includes each expected input location.
model = "package bench\n// 모델 " + "x" * 1024 + "\ndata class Payload(\n" +
        (0...50).map { |i| "    val field#{i}: String" }.join(",\n") + "\n)"
measure_kotlin("model_mask", iterations) do
  Noir::KotlinSourceMask.visible(model).bytesize
end

handler = String.build do |io|
  io << "fun Route.api() {\n"
  20.times do |i|
    io << "get(\"/items/#{i}\") {\n"
    io << "val params = call.request.queryParameters\n"
    io << "val page = params.get(\"page\")\n"
    io << "val auth = call.request.header(\"Authorization\")\n"
    io << "val session = call.request.cookies[\"session\"]\n"
    io << "call.respond(repository.fetch(page, auth, session))\n}\n"
  end
  io << "}\n"
end
measure_kotlin("ktor_handlers", Math.max(1, iterations // 20)) do
  routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(handler)
  routes.sum { |r| 1 + r.query_params.size + r.header_params.size + r.cookie_params.size }
end

response_only = String.build do |io|
  io << "fun Route.api() {\n"
  20.times { |i| io << %(get("/health/#{i}") { call.respondText("ok") }\n) }
  io << "}\n"
end
empty_handlers = "fun Route.api() {\n" + (0...20).map { |i| %(get("/empty/#{i}") {}) }.join('\n') + "\n}"
measure_kotlin("ktor_empty_handlers", Math.max(1, iterations // 20)) do
  Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(empty_handlers).size
end
measure_kotlin("ktor_response_handlers", Math.max(1, iterations // 20)) do
  Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(response_only).sum { |r| 1 + r.query_params.size + r.header_params.size }
end

scoped_handler = <<-KT
  fun Route.api() {
      get("/scoped") {
          call.parameters.let { p -> p["page"] }
          call.request.headers.also { it["X-Key"] }
          call.request.cookies.takeIf { it["sid"] != null }
      }
  }
  KT
measure_kotlin("ktor_scoped_handlers", Math.max(1, iterations // 20)) do
  routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(scoped_handler)
  routes.sum { |r| 1 + r.query_params.size + r.header_params.size + r.cookie_params.size }
end

# Model a shared module index reused by many small routing files. Build
# both the qualified names and the short aliases outside the timed loop.
resource_sources = (0...16).map do |file|
  start = file * 50
  definitions = (start...(start + 50)).map { |i| %(@Resource("/resource/#{i}") class Item#{i}(val page: Int)) }.join('\n')
  "package model\n#{definitions}"
end
measure_kotlin("ktor_resource_index", Math.max(1, iterations // 500)) do
  entries = resource_sources.flat_map do |resource_source|
    Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(resource_source)
  end
  Noir::TreeSitterKotlinKtorRouteExtractor.compose_resources(entries).size
end
raws = resource_sources.flat_map do |resource_source|
  Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(resource_source)
end
raise "missing benchmark resources" unless raws.size == 800
resources = Noir::TreeSitterKotlinKtorRouteExtractor.compose_resources(raws)
typed = <<-KT
  package bench
  import io.ktor.server.resources.*
  import io.ktor.server.routing.*
  import model.*
  fun Route.routes() {
      get<Item1> {}
      get<Item20> {}
      get<Item300> {}
      get<Item799> {}
  }
  KT
measure_kotlin("ktor_resources", Math.max(1, iterations // 5)) do
  routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(typed, resource_paths: resources)
  routes.sum { |route| route.path.bytesize + route.query_params.size }
end

require "../src/miniparsers/http4k_extractor_ts"

http4k = "import org.http4k.core.*\nimport org.http4k.routing.*\nval app = routes(\n" +
         (0...20).map do |i|
           %("/items/#{i}" bind Method.GET to { req: Request ->\n) +
             %(val page = req.query("page")\nval key = req.header("X-Key")\nResponse(OK).body(fetch(page, key))\n})
         end.join(",\n") + "\n)"
measure_kotlin("http4k_handlers", Math.max(1, iterations // 20)) do
  routes = Noir::TreeSitterHttp4kExtractor.extract_routes(http4k)
  routes.sum { |r| 1 + r.query_params.size + r.header_params.size }
end
