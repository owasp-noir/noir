require "json"
require "../src/miniparsers/ts_contract_extractor"
require "../src/miniparsers/ts_decorator_extractor"

# Run the same compiled harness at each revision; report allocations as well
# as time so a faster GC schedule cannot masquerade as less parser work.
size = (ARGV[0]? || "400").to_i
iterations = (ARGV[1]? || "7").to_i
template_size = (ARGV[2]? || "200").to_i
abort "expected positive size and iterations, template size >= 4" unless size > 0 && iterations > 0 && template_size >= 4
schema = "z.object({#{(0...80).map { |i| "field#{i}: z.string()" }.join(',')}})"
routes = (0...size).map { |i| "r#{i}: { method: 'POST', path: '/items/:id/#{i}', body: Shared }" }.join(',')
source = "const Shared = #{schema}; const contract = c.router({#{routes}})"
inline = "const contract = c.router({#{(0...size).map { |i| "r#{i}: { method: 'POST', path: '/items/:id/#{i}', body: #{schema} }" }.join(',')}})"
plain = ("export function helper() { return { value: 1 }; }\n" * size)
decorated = "@Controller('items') class Items { #{(0...size).map { |i| "@Get('#{i}') get#{i}() { return { value: #{i} }; }" }.join(' ')} }"
effect_size = size * 150
effect = "const g = HttpApiGroup.make('g')#{".add(HttpApiEndpoint.get('a', '/a'))" * effect_size}\n"

# Include CPU time so scheduling delays are visible. Check the full
# extraction outside the measured region, including parameter order.
private def measure(name, size, iterations, input, &)
  samples = [] of Float64
  cpu = [] of Float64
  allocations = [] of UInt64
  iterations.times do
    GC.collect
    cpu_start = Process.times
    before = GC.stats.total_bytes
    started = Time.instant
    result = yield input
    elapsed = Time.instant - started
    allocated = GC.stats.total_bytes - before
    cpu_end = Process.times
    samples << elapsed.total_milliseconds
    cpu << (cpu_end.utime + cpu_end.stime - cpu_start.utime - cpu_start.stime) * 1000
    allocations << allocated

    case result
    when Array(Noir::TSContractExtractor::Route)
      raise "wrong route count for #{name}" unless result.size == size
      result.each_with_index do |route, i|
        case name
        when "effect_chain"
          raise "wrong literal endpoint" unless route.method == "GET" && route.path == "/a" && route.params.empty?
        when "effect_template"
          raise "wrong template endpoint" unless route.method == "GET" && route.path == "/v1/items/#{i}" && route.params.empty?
        else
          raise "wrong schema route" unless route.method == "POST" && route.path == "/items/:id/#{i}"
          raise "wrong schema fields" unless route.params == EXPECTED_FIELDS
        end
      end
    else
      count = result.sum(&.methods.size)
      raise "wrong method count" unless count == (name == "no_decorators" ? 0 : size)
    end
  end
  mid = iterations // 2
  puts({scenario: name, size: size, median_ms: samples.sort[mid], median_cpu_ms: cpu.sort[mid], median_bytes: allocations.sort[mid]}.to_json)
end

EXPECTED_FIELDS = (0...80).map { |i| {"field#{i}", "json"} }
{"shared_schema" => source, "inline_schema" => inline}.each do |name, input|
  measure(name, size, iterations, input) { |text| Noir::TSContractExtractor.ts_rest(text, "contract.ts") }
end
{"no_decorators" => plain, "decorated" => decorated}.each do |name, input|
  measure(name, size, iterations, input) { |text| Noir::TsDecoratorExtractor.extract(text, "helpers.ts") }
end
measure("effect_chain", effect_size, iterations, effect) { |text| Noir::TSContractExtractor.effect(text, "api.ts") }

# The literal chain above never looks up a binding. Measure increasing
# template chains separately, with the same route count on both revisions.
{template_size // 4, template_size // 2, template_size}.each do |length|
  input = String.build do |io|
    io << "const base = '/v1'; const g = HttpApiGroup.make('g')"
    length.times { |i| io << ".add(HttpApiEndpoint.get('r#{i}', `${base}/items/#{i}`))" }
  end
  measure("effect_template", length, iterations, input) { |text| Noir::TSContractExtractor.effect(text, "api.ts") }
end
