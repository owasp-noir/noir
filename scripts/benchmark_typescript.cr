require "json"
require "../src/miniparsers/ts_contract_extractor"
require "../src/miniparsers/ts_decorator_extractor"

# Run the same compiled harness at each revision; report allocations as well
# as time so a faster GC schedule cannot masquerade as less parser work.
size = (ARGV[0]? || "400").to_i
iterations = (ARGV[1]? || "7").to_i
schema = "z.object({#{(0...80).map { |i| "field#{i}: z.string()" }.join(',')}})"
routes = (0...size).map { |i| "r#{i}: { method: 'POST', path: '/items/:id/#{i}', body: Shared }" }.join(',')
source = "const Shared = #{schema}; const contract = c.router({#{routes}})"
inline = "const contract = c.router({#{(0...size).map { |i| "r#{i}: { method: 'POST', path: '/items/:id/#{i}', body: #{schema} }" }.join(',')}})"
plain = ("export function helper() { return { value: 1 }; }\n" * size)
decorated = "@Controller('items') class Items { #{(0...size).map { |i| "@Get('#{i}') get#{i}() { return { value: #{i} }; }" }.join(' ')} }"
effect_size = size * 150
effect = "const g = HttpApiGroup.make('g')#{".add(HttpApiEndpoint.get('a', '/a'))" * effect_size}\n"

{"shared_schema" => source, "inline_schema" => inline, "no_decorators" => plain, "decorated" => decorated, "effect_chain" => effect}.each do |name, input|
  samples = [] of Float64
  allocations = [] of UInt64
  iterations.times do
    GC.collect
    before = GC.stats.total_bytes
    count = 0
    elapsed = Time.measure do
      if name == "effect_chain"
        count = Noir::TSContractExtractor.effect(input, "api.ts").size
      elsif name.ends_with?("schema")
        extracted = Noir::TSContractExtractor.ts_rest(input, "contract.ts")
        raise "wrong parameter count" unless extracted.all? { |route| route.params.size == 80 }
        count = extracted.size
      else
        classes = Noir::TsDecoratorExtractor.extract(input, "helpers.ts")
        count = classes.sum(&.methods.size)
      end
    end
    expected_count = name == "effect_chain" ? effect_size : (name == "no_decorators" ? 0 : size)
    raise "wrong route count: #{count}" unless count == expected_count
    samples << elapsed.total_milliseconds
    allocations << GC.stats.total_bytes - before
  end
  puts({scenario: name, size: name == "effect_chain" ? effect_size : size, median_ms: samples.sort[samples.size // 2], median_bytes: allocations.sort[allocations.size // 2]}.to_json)
end
