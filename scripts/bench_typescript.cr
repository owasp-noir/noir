# Reproducible microbenchmarks: five samples after a warmup, with result counts.
# Run through scripts/compile_gate.sh and use identical compiler flags for both refs.
# On Linux append --link-flags=-Wl,--no-export-dynamic.
require "../src/miniparsers/ts_dto_resolver"
require "../src/miniparsers/ts_decorator_extractor"
require "../src/miniparsers/ts_contract_extractor"

def measure(name : String, expected : Int32, &)
  yield
  5.times do
    GC.collect
    before = GC.stats.total_bytes
    started = Time.instant
    count = yield
    raise "#{name}: expected #{expected}, got #{count}" unless count == expected
    puts({name: name, seconds: (Time.instant - started).total_seconds,
          allocated_bytes: GC.stats.total_bytes - before, count: count}.to_json)
  end
end

source = String.build do |io|
  io << "class Base {"
  80.times { |i| io << "f#{i}: string;" }
  io << "}"
  20.times { |i| io << "class D#{i} extends #{i == 0 ? "Base" : "D#{i - 1}"} { x#{i}: number; }" }
end
resolver = Noir::TsDtoResolver.new { |_| source }
measure("repeated_dto_fields", 100_000) do
  count = 0
  1000.times { count += resolver.fields("D19", "dto.ts").try(&.size) || 0 }
  count
end
measure("repeated_dto_metadata", 80_000) do
  count = 0
  1000.times { count += resolver.field_metadata("Base", "dto.ts").size }
  count
end

controllers = (0...400).map { |i| "@Controller('/c#{i}') class C#{i} { @Get('/x') read(@Query('q') q: string) {} }" }.join('\n')
measure("decorated_controllers", 400) { Noir::TsDecoratorExtractor.extract(controllers, "controllers.ts").size }
contract = "const Base = z.object({ a: z.string(), b: z.string() }); const api = c.router({" +
           (0...1000).map { |i| "r#{i}: { method: 'POST', path: '/r#{i}', body: Base }" }.join(',') + "})"
measure("shared_contract_schema", 1000) { Noir::TSContractExtractor.ts_rest(contract, "api.ts").size }

measure("repeated_contract_path_slots", 0) do
  route = Noir::TSContractExtractor::Route.new("GET", "/items/:id", 1)
  names = ["id"]
  20_000.times { route.add_fields(names, "query") }
  route.params.size
end

fields = (0...2400).map { |i| "field#{i}" }
members = fields.to_h { |name| {name, Noir::TsDtoModule::Member.new("string", nil, nil)} }
shape = Noir::TsDtoModule::Shape.new(fields, members: members)
selected = fields.each_with_index.compact_map { |name, i| name if i.even? }.to_a
measure("wide_dto_projection", 24_000) do
  count = 0
  20.times { count += shape.select_keys(selected, true).members.size }
  count
end
