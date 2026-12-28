require "json"
require "../src/miniparsers/ts_contract_extractor"

# Build with --release at both revisions. An optional third argument
# selects one workload for isolated RSS measurements.
size = (ARGV[0]? || "4000").to_i
iterations = (ARGV[1]? || "5").to_i
abort "expected positive size and iterations" unless size > 0 && iterations > 0

VERBS   = {"get", "post", "del", "patch"}
METHODS = {"GET", "POST", "DELETE", "PATCH"}
IMPORTS = "import { HttpApiGroup, HttpApiEndpoint } from '@effect/platform'\n"

private def workload(name, size)
  projected = name.in?("projected", "bindings")
  String.build do |io|
    io << (projected ? IMPORTS.sub("@effect/platform", "effect/http-api") : IMPORTS)
    if name == "shared"
      io << "import { Schema } from 'effect'\n"
      io << "const Input = Schema.Struct({ name: Schema.String, count: Schema.Number })\n"
      io << "const Headers = Schema.Struct({ 'x-id': Schema.String })\n"
    end
    if name == "projected"
      io << "import { Schema, Struct } from 'effect'\n"
      io << "const Base = Schema.Struct({ title: Schema.String, id: Schema.String, internal: Schema.Boolean })\n"
      io << "const Public = Base.mapFields(Struct.omit(['internal'])).pipe(Schema.encodeKeys({ id: 'item_id' }))\n"
    elsif name == "bindings"
      io << "import { Struct as record, encodeKeys, String as text } from 'effect/Schema'\n"
      io << "import { omit } from 'effect/Struct'\n"
      io << "const hide = omit(['internal']), rename = encodeKeys({ id: 'item_id' })\n"
      io << "const Public = record({ title: text, id: text, internal: text }).mapFields(hide).pipe(rename)\n"
    end
    io << "const base = '/v1'\n" if name == "templates"
    io << "export const routes = HttpApiGroup.make('items')\n"
    size.times do |i|
      verb = VERBS[i % VERBS.size]
      verb = "delete" if projected && verb == "del"
      path = name == "templates" ? "`${base}/items/#{i}`" : "'/items/#{i}'"
      io << "  .add(HttpApiEndpoint." << verb << "('r" << i << "', " << path
      io << ", { query: Public }" if projected
      io << ")"
      case name
      when "schemas"
        io << ".setHeaders(Schema.Struct({ token: Schema.String }))"
      when "general"
        # Computed keys require full AST extraction.
        io << ".setHeaders(Schema.Struct({ ['to' + 'ken']: Schema.String }))"
      when "shared"
        io << ".setPayload(Input).setHeaders(Headers).addSuccess(Schema.Void)"
      when "nested"
        io << ".setPayload(Schema.Struct({ user: Schema.Struct({ id: Schema.Number }) }))"
      end
      io << ")\n"
    end
    unless name == "templates"
      io << "  .prefix('/v1')\n"
      # Metadata only appears after the last addition.
      io << "  .annotate(Title, 'Items')\n" if name == "wrapped"
    end
  end
end

private def measure(name, source, size, iterations)
  first_line = {"templates" => 4, "shared" => 6, "projected" => 6, "bindings" => 7}[name]? || 3
  times = [] of Float64
  allocations = [] of UInt64
  cpu = [] of Float64
  iterations.times do
    GC.collect
    before = GC.stats.total_bytes
    started = Process.times
    start = Time.instant
    if name == "parse"
      Noir::TreeSitter.parse_js_family(source, "api.ts") { |root| raise "invalid tree" if root.id.null? }
    else
      routes = Noir::TSContractExtractor.effect(source, "api.ts")
    end
    times << (Time.instant - start).total_milliseconds
    stopped = Process.times
    allocations << GC.stats.total_bytes - before
    cpu << (stopped.utime + stopped.stime - started.utime - started.stime) * 1000
    next unless routes
    raise "wrong count" unless routes.size == size
    routes.each_with_index do |route, i|
      raise "wrong method" unless route.method == METHODS[i % METHODS.size]
      raise "wrong path" unless route.path == "/v1/items/#{i}"
      raise "wrong line" unless route.line == i + first_line
      case name
      when "shared"
        location = route.method == "GET" ? "query" : "json"
        raise "wrong shared fields" unless route.params == [{"name", location}, {"count", location}, {"x-id", "header"}]
      when "nested"
        location = route.method == "GET" ? "query" : "json"
        raise "wrong nested fields" unless route.params == [{"user", location}]
      when "projected", "bindings"
        raise "wrong encoded query" unless route.params == [{"title", "query"}, {"item_id", "query"}]
      when "schemas", "general"
        raise "wrong headers" unless route.params == [{"token", "header"}]
      else
        raise "unexpected params" unless route.params.empty?
      end
    end
  end
  mid = iterations // 2
  puts({scenario: name, size: size, median_ms: times.sort[mid], median_cpu_ms: cpu.sort[mid], median_bytes: allocations.sort[mid]}.to_json)
end

scenarios = {"parse", "literal", "templates", "schemas", "wrapped", "shared", "nested", "general", "projected", "bindings"}
abort "unknown scenario" if ARGV[2]? && !scenarios.includes?(ARGV[2])
scenarios.each do |name|
  next if ARGV[2]? && ARGV[2] != name
  measure(name, workload(name, size), size, iterations)
end
