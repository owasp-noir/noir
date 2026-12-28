# Build the same driver against both revisions with --release --no-debug.
# Each iteration reuses the parsed tree, as the Spring adapter does.
require "../src/models/logger"
require "../src/miniparsers/kotlin_parameter_extractor_ts"
require "../src/miniparsers/kotlin_route_extractor_ts"

private alias SpringParams = Noir::TreeSitterKotlinParameterExtractor

private def benchmark_handlers(label : String, signature : String, body : String, iterations : Int32)
  source = String.build do |io|
    io << "class Controller {\n"
    100.times do |i|
      io << "@GetMapping(\"/items/" << i << "\")\nfun list" << i << "(" << signature.gsub("INPUT", "input#{i}") << ") {\n"
      io << body.gsub("INPUT", "input#{i}") << "\n}\n"
    end
    io << "}\n"
  end
  fields = Hash(String, Array(SpringParams::FieldInfo)).new
  constants = Hash(String, String).new
  injected = Set(String).new
  Noir::TreeSitter.parse_kotlin(source) do |root|
    methods = SpringParams.index_functions_from(root, source)
    raise "lost methods" unless methods.size == 100
    GC.collect
    before = GC.stats.total_bytes
    start = Process.times
    checksum = 0_i64
    iterations.times do
      methods.each_value do |method|
        params = if label == "functional"
                   SpringParams.extract_server_request_parameters_from_method(method, source, "GET", nil, fields)
                 else
                   SpringParams.extract_method_parameters_from_method(method, source, "GET", nil, fields, constants, constants, injected, injected)
                 end
        checksum += params.size
      end
    end
    finish = Process.times
    allocated = GC.stats.total_bytes - before
    cpu_ms = (finish.utime - start.utime + finish.stime - start.stime) * 1000
    puts "#{label} #{cpu_ms.round(3)} #{allocated} #{checksum}"
  end
end

iterations = (ARGV.first? || "100").to_i
raise "iterations must be positive" unless iterations.positive?
benchmark_handlers("annotated", %(@RequestParam("page") INPUT: Int, @RequestHeader("X-Org") org: String, @CookieValue("session") sid: String), "save(INPUT, org, sid)", iterations)
benchmark_handlers("servlet", "INPUT: HttpServletRequest", %(save(INPUT.getParameter("page"), INPUT.getHeader("X-Org"))), iterations)
benchmark_handlers("maps", "@RequestParam INPUT: Map<String, String>, @RequestHeader headers: HttpHeaders", %(save(INPUT["page"], headers.getFirst("X-Org"))), iterations)
benchmark_handlers("functional", "INPUT: ServerRequest", %(save(INPUT.queryParam("page"), INPUT.headers().firstHeader("X-Org"))), iterations)

# The adapter has already parsed the source. Include the handler and
# callee checks here so a missing registration cannot look like a speedup.
private def benchmark_spring_routes(kind : String, iterations : Int32)
  source = String.build do |io|
    io << "class Api {\n"
    io << "fun routes(h: Handler) = coRouter {\n" unless kind == "controller"
    100.times do |i|
      case kind
      when "controller"
        io << "@GetMapping(\"/items/" << i << "\")\nfun list" << i << "() = emptyList<String>()\n"
      when "reference"
        io << "GET(\"/items/" << i << "\", h::list" << i << ")\n"
      when "inline"
        io << "GET(\"/items/" << i << "\") { audit.record() }\n"
      end
    end
    io << "}\n" unless kind == "controller"
    io << "}\n"
  end
  constants = Hash(String, String).new
  Noir::TreeSitter.parse_kotlin(source) do |root|
    routes = Noir::TreeSitterKotlinRouteExtractor.extract_routes_from(root, source, constants, constants)
    raise "lost routes" unless routes.size == 100
    routes.each_with_index do |route, i|
      raise "wrong route" unless route.verb == "GET" && route.path == "/items/#{i}"
      raise "wrong reference" if kind == "reference" && route.handler_reference != "h::list#{i}"
      raise "wrong callee" if kind == "inline" && route.inline_callees.first[:name] != "audit.record"
    end
    GC.collect
    before = GC.stats.total_bytes
    start = Process.times
    checksum = 0_i64
    iterations.times do
      checksum += Noir::TreeSitterKotlinRouteExtractor.extract_routes_from(root, source, constants, constants).size
    end
    finish = Process.times
    allocated = GC.stats.total_bytes - before
    cpu_ms = (finish.utime - start.utime + finish.stime - start.stime) * 1000
    puts "#{kind} #{cpu_ms.round(3)} #{allocated} #{checksum}"
  end
end

%w[controller reference inline].each { |kind| benchmark_spring_routes(kind, iterations) }
