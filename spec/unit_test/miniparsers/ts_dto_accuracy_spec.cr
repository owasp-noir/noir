require "spec"
require "../../../src/miniparsers/ts_dto_resolver"

describe "TypeScript DTO accuracy" do
  it "uses the TypeScript grammar for uppercase module extensions" do
    source = "const value = <string>input; export class Input { id: string; }"
    %w[input.TS input.MTS input.CTS].each do |path|
      Noir::TsDtoResolver.new { |_| source }.fields("Input", path).should eq(["id"])
    end
  end

  it "reads computed literal DTO keys without losing neighboring fields" do
    source = %q(class Input { ['x-id']: string; [('x-tag' as const)]: string; own: number; })
    Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should eq(%w[x-id x-tag own])
  end

  it "normalizes numeric property names to their runtime keys" do
    source = "class Input { [42]: string; 0x10: string; 1_000: string; 1e2: string; 1.5: string; }"
    Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should eq(%w[42 16 1000 100 1.5])
  end

  it "follows immutable computed key aliases declared after a DTO" do
    source = %q(class Input { [alias]: string; [count]: number; } const alias = key; const key = 'x-id' as const; const count = 42;)
    Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should eq(%w[x-id 42])
    Noir::TsDtoResolver.new { |_| "const a = b; const b = a; class Input { [a]: string }" }.fields("Input", "dto.ts").should be_nil
  end

  it "uses const tokens and rejects reassigned schema bindings" do
    source = "let Stale = z.object({ wrong: z.string() }); Stale = dynamic(); const\tkey = 'live'; class Input { [key]: string }"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Stale", "dto.ts").should be_nil
    resolver.fields("Input", "dto.ts").should eq(["live"])
  end

  it "unwraps parenthesized DTO type aliases and inline annotations" do
    source = "class Original { id: string } type Input = ((Original));"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(["id"])
    resolver.fields("(({ name: string }))", "dto.ts").should eq(["name"])
  end

  it "combines every known DTO intersection operand" do
    source = "interface Base { id: string } type Input = Base & { name: string }; type Unknown = Base & External;"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(%w[name id])
    resolver.fields("Unknown", "dto.ts").should be_nil
    resolver.fields("Base | { other: string }", "dto.ts").should be_nil
  end

  it "expands item fields of readonly DTO array aliases" do
    source = "interface Item { id: string } type Input = readonly (Item)[];"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(["id"])
    resolver.fields("readonly { name: string }[]", "dto.ts").should eq(["name"])
    resolver.fields("string[]", "dto.ts").should be_nil
  end

  it "resolves hoisted mapped-type imports after a class declaration" do
    source = %q(class Input extends Select(Base, ['id']) {} import { PickType as Select } from '@nestjs/mapped-types'; class Base { id: string; secret: string; })
    Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should eq(["id"])
  end

  it "expands generic DTO arrays without confusing locally declared Array types" do
    source = "interface Item { id: string } type Input = ReadonlyArray<Item>;"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(["id"])
    resolver.fields("Array<Item>", "dto.ts").should eq(["id"])
    shadowed = Noir::TsDtoResolver.new { |_| "interface Array<T> { own: string } interface Item { wrong: string }" }
    shadowed.fields("Array<Item>", "dto.ts").should eq(["own"])
  end

  it "preserves data fields of readonly utility types" do
    source = "interface Original { id: string; name?: string } type Input = Readonly<Original>;"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(%w[id name])
    resolver.fields("Readonly<{ query?: string }>", "dto.ts").should eq(["query"])
  end

  it "selects exact DTO keys with the Pick utility" do
    source = %q(interface Base { id: string; name: string; secret: string } type Input = Pick<Base, 'id' | 'name'>;)
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(%w[id name])
    resolver.fields("Pick<Base, never>", "dto.ts").should eq([] of String)
    resolver.fields("Pick<Base, Dynamic>", "dto.ts").should be_nil
  end

  it "composes Omit with Pick without changing the source shape" do
    source = %q(interface Base { id: string; name: string; secret: string } type Input = Omit<Pick<Base, 'id' | 'name'>, 'name'>;)
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(["id"])
    resolver.fields("Base", "dto.ts").should eq(%w[id name secret])
    resolver.fields("Omit<Base, never>", "dto.ts").should eq(%w[id name secret])
  end

  it "expands finite Record keys while keeping dictionaries opaque" do
    source = %q(type Input = Record<'query' | 'sort', string>;)
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(%w[query sort])
    resolver.field_metadata("Input", "dto.ts")["query"][0].not_nil!.data_type.should eq("string")
    resolver.fields("Record<string, unknown>", "dto.ts").should be_nil
  end

  it "preserves optional presence in Partial DTO utilities" do
    source = "type Input = Partial<{ id: string; active: boolean }>;"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(%w[id active])
    resolver.field_metadata("Input", "dto.ts").values.map(&.[1]).should eq([false, false])
  end

  it "lets Required override optional DTO utility members" do
    source = "type Input = Required<Partial<{ id?: string; active?: boolean }>>;"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(%w[id active])
    resolver.field_metadata("Input", "dto.ts").values.map(&.[1]).should eq([true, true])
  end

  it "merges reopened interfaces and class interface augmentations" do
    source = "interface Input { id: string } interface Input { name: string } interface Model { extra: string } class Model { own: number }"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(%w[id name])
    resolver.fields("Model", "dto.ts").should eq(%w[extra own])
  end

  it "retains schemas and optional presence of constructor parameter properties" do
    source = "class Input { constructor(public id: string, readonly count?: number, private secret?: string) {} }"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(%w[id count])
    metadata = resolver.field_metadata("Input", "dto.ts")
    metadata["id"][0].not_nil!.data_type.should eq("string")
    metadata["count"][0].not_nil!.data_type.should eq("number")
    metadata["count"][1].should be_false
  end

  it "excludes callable member types and asserted function initializers" do
    source = "class Input { callback?: (() => void) | undefined; fn = (() => 1) as Fn; callable: { (x: string): void }; own: string; constructor(public cb: () => void, public live: string) {} }"
    Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should eq(%w[own live])
  end

  it "binds namespaced mapped-type helpers to their actual packages" do
    source = %q(import * as mapped from '@nestjs/mapped-types'; class Base { id: string; secret: string } class Input extends mapped.PickType(Base, ['id']) {})
    Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should eq(["id"])
    %q(import { PickType } from './custom'; class Base { wrong: string } class Input extends PickType(Base, ['wrong']) {}).tap do |fake|
      Noir::TsDtoResolver.new { |_| fake }.fields("Input", "dto.ts").should be_nil
    end
  end

  it "resolves enum field keys before their textual declaration" do
    source = %q(class Input { [Keys.Id]: string } export enum Keys { Id = 'x-id' })
    Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should eq(["x-id"])
  end

  it "retains numeric enum auto increments and explicit resets" do
    source = "enum Mode { First, Second, Third = 10, Fourth } class Input { mode: Mode }"
    schema = Noir::TsDtoResolver.new { |_| source }.field_metadata("Input", "dto.ts")["mode"][0].not_nil!
    schema.data_type.should eq("integer")
    schema.enum_values.should eq([0_i64, 1_i64, 10_i64, 11_i64])
    bad = "enum Mode { First = runtime(), Second } class Input { mode: Mode }"
    Noir::TsDtoResolver.new { |_| bad }.field_metadata("Input", "dto.ts")["mode"][0].should be_nil
  end

  it "resolves earlier enum member references without copying duplicate values" do
    source = %q(enum Key { Id = 'x-id', Alias = Id } enum Slot { First = 7, Alias = Slot.First } class Input { [Key.Alias]: string; [Slot.Alias]: number; key: Key })
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(%w[x-id 7 key])
    resolver.field_metadata("Input", "dto.ts")["key"][0].not_nil!.enum_values.should eq(["x-id"])
  end

  it "retains nondecimal, fractional, and heterogeneous enum schemas" do
    source = %q(enum Scale { Small = 0x10, Large = 1_000, Fraction = 1.5, Next } enum Mixed { Text = 'x', Number = 7 } class Input { scale: Scale; mixed: Mixed })
    metadata = Noir::TsDtoResolver.new { |_| source }.field_metadata("Input", "dto.ts")
    metadata["scale"][0].not_nil!.data_type.should eq("number")
    metadata["scale"][0].not_nil!.enum_values.should eq([16_i64, 1000_i64, 1.5, 2.5])
    metadata["mixed"][0].not_nil!.types.should eq(%w[string integer])
  end

  it "follows scalar type aliases and bounds recursive metadata" do
    source = "type Id = string; type UserId = Id; type Cycle = Cycle; class Input { id: UserId; cyclic: Cycle; tags: Id[] }"
    metadata = Noir::TsDtoResolver.new { |_| source }.field_metadata("Input", "dto.ts")
    metadata["id"][0].not_nil!.data_type.should eq("string")
    metadata["tags"][0].not_nil!.items.not_nil!.data_type.should eq("string")
    metadata["cyclic"][0].should be_nil
  end

  it "parses readonly and spaced array annotations as TypeScript syntax" do
    source = "class Input { names: readonly (string) [ ]; counts: ReadonlyArray < number >; }"
    metadata = Noir::TsDtoResolver.new { |_| source }.field_metadata("Input", "dto.ts")
    metadata["names"][0].not_nil!.items.not_nil!.data_type.should eq("string")
    metadata["counts"][0].not_nil!.items.not_nil!.data_type.should eq("number")
  end

  it "retains literal scalar schemas through type aliases" do
    source = %q(type State = 'ready'; class Input { state: State; score: -1.5; hex: 0x10; enabled: false })
    metadata = Noir::TsDtoResolver.new { |_| source }.field_metadata("Input", "dto.ts")
    metadata["state"][0].not_nil!.enum_values.should eq(["ready"])
    metadata["score"][0].not_nil!.enum_values.should eq([-1.5])
    metadata["hex"][0].not_nil!.enum_values.should eq([16_i64])
    metadata["enabled"][0].not_nil!.enum_values.should eq([false])
  end

  it "preserves nullable literal unions and widens unconstrained alternatives" do
    source = %q(class Input { state: 'a' | 'b' | null; widened: 'x' | string; mixed: string | number; unknown: 'x' | External })
    metadata = Noir::TsDtoResolver.new { |_| source }.field_metadata("Input", "dto.ts")
    metadata["state"][0].not_nil!.enum_values.should eq(%w[a b])
    metadata["state"][0].not_nil!.nullable.should be_true
    metadata["widened"][0].not_nil!.enum_values.should be_nil
    metadata["mixed"][0].not_nil!.types.should eq(%w[string number])
    metadata["unknown"][0].should be_nil
  end

  it "preserves item schemas and precedence in array unions" do
    source = "class Input { items: string[] | number[]; nullableItems: (string | null)[]; outer: string | null[] }"
    metadata = Noir::TsDtoResolver.new { |_| source }.field_metadata("Input", "dto.ts")
    metadata["items"][0].not_nil!.items.not_nil!.types.should eq(%w[string number])
    metadata["nullableItems"][0].not_nil!.items.not_nil!.nullable.should be_true
    metadata["nullableItems"][0].not_nil!.nullable.should be_nil
    metadata["outer"][0].not_nil!.types.should eq(%w[string array])
    metadata["outer"][0].not_nil!.nullable.should be_nil
  end

  it "retains tuple item kinds without exposing tuple labels as request fields" do
    source = "class Input { tuple: readonly [name: string, count?: number, ...flags: boolean[]]; nullable: [null, string] }"
    metadata = Noir::TsDtoResolver.new { |_| source }.field_metadata("Input", "dto.ts")
    metadata["tuple"][0].not_nil!.items.not_nil!.types.should eq(%w[string number boolean])
    metadata["nullable"][0].not_nil!.items.not_nil!.data_type.should eq("string")
    metadata["nullable"][0].not_nil!.items.not_nil!.nullable.should be_true
  end

  it "retains inherited schemas while honoring projections and overrides" do
    source = %q(enum Role { Reader = 'read' } class Base { role: Role; active?: boolean; id: number } class Input extends Base { id: string } class Selected extends PickType(Input, ['id', 'role']) {})
    resolver = Noir::TsDtoResolver.new { |_| source }
    metadata = resolver.field_metadata("Input", "dto.ts")
    metadata["role"][0].not_nil!.enum_values.should eq(["read"])
    metadata["active"][1].should be_false
    metadata["id"][0].not_nil!.data_type.should eq("string")
    resolver.field_metadata("Selected", "dto.ts").keys.should eq(%w[role id])
  end

  it "bounds allocations across repeated metadata inheritance diamonds" do
    source = String.build do |io|
      io << "interface D0 { id: string }"
      18.times do |i|
        io << "interface L#{i} extends D#{i} {} interface R#{i} extends D#{i} {} type D#{i + 1} = L#{i} & R#{i};"
      end
    end
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("D18", "dto.ts").should eq(["id"])
    before = GC.stats.total_bytes
    resolver.field_metadata("D18", "dto.ts").keys.should eq(["id"])
    (GC.stats.total_bytes - before).should be < 3 * 1024 * 1024
  end

  it "retains metadata of inline object and utility annotations" do
    resolver = Noir::TsDtoResolver.new { |_| "interface Base { id: string; secret: string }" }
    selected = resolver.field_metadata("Partial<Pick<Base, 'id'>>", "dto.ts")
    selected.keys.should eq(["id"])
    selected["id"][0].not_nil!.data_type.should eq("string")
    selected["id"][1].should be_false
    resolver.field_metadata("{ active?: boolean }", "dto.ts")["active"][1].should be_false
  end

  it "carries Nest mapped presence through inherited DTO members" do
    source = "class Base { id: string; optional?: number } class Input extends PartialType(Base) {} class RequiredInput extends RequiredType(Input) {}"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.field_metadata("Input", "dto.ts").values.map(&.[1]).should eq([false, false])
    resolver.field_metadata("RequiredInput", "dto.ts").values.map(&.[1]).should eq([true, true])
    resolver.field_metadata("Base", "dto.ts")["id"][1].should be_nil
  end

  it "resolves aliased and namespaced validation decorators" do
    source = %q(import { IsOptional as Optional, IsEnum as Enum } from 'class-validator'; import * as v from 'class-validator'; enum Role { Reader = 'read' } class Input { @Optional() q: string; @v.IsDefined() active: boolean; @Enum(Role) role: string })
    metadata = Noir::TsDtoResolver.new { |_| source }.field_metadata("Input", "dto.ts")
    metadata["q"][1].should be_false
    metadata["active"][1].should be_true
    metadata["role"][0].not_nil!.enum_values.should eq(["read"])
    foreign = %q(import { IsOptional } from './custom'; class Input { @IsOptional() id: string })
    Noir::TsDtoResolver.new { |_| foreign }.field_metadata("Input", "dto.ts")["id"][1].should be_nil
  end

  it "normalizes namespace references without retaining comment trivia" do
    source = "type Input = Models /* note */ . Original;"
    table = Noir::TsDtoModule.parse(source, "dto.ts")
    table.declarations["Input"].bases.first.name.should eq("Models.Original")
    schema = Noir::TsTypeSchema.parse("Models /* note */ . Role", Set(String).new) do |name|
      ParamSchema.new("string") if name == "Models.Role"
    end
    schema.not_nil!.data_type.should eq("string")
  end

  it "requires wrapper proof before inheriting DTO metadata" do
    source = "class Base { id: string } function replace(schema) { return z.object({ other: s }) } function keep(schema) { return schema.describe('input') } class Wrong extends replace(Base) {} class Input extends keep(Base) {}"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.field_metadata("Wrong", "dto.ts").should be_empty
    resolver.field_metadata("Input", "dto.ts")["id"][0].not_nil!.data_type.should eq("string")
  end

  it "uses the declaring module literals in inline DTO annotations" do
    source = %q(const key = 'x-id'; enum Keys { Flag = 'active' })
    resolver = Noir::TsDtoResolver.new { |_| source }
    type = "{ [key]: string; [Keys.Flag]?: boolean }"
    resolver.fields(type, "dto.ts").should eq(%w[x-id active])
    resolver.field_metadata(type, "dto.ts")["active"][1].should be_false
  end

  it "shares repeated DTO expansion without sharing mutable result arrays" do
    fields = (0...80).map { |i| "f#{i}: string;" }.join
    source = "class Base { #{fields} }" + (0...20).map { |i| "class D#{i} extends #{i == 0 ? "Base" : "D#{i - 1}"} {}" }.join
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("D19", "dto.ts").not_nil!.clear
    before = GC.stats.total_bytes
    1000.times { resolver.fields("D19", "dto.ts").not_nil!.size.should eq(80) }
    (GC.stats.total_bytes - before).should be < 2 * 1024 * 1024
  end

  it "reuses parsed inline annotations including unresolved dictionary shapes" do
    resolver = Noir::TsDtoResolver.new { |_| "interface Base { id: string }" }
    type = "Pick<Base, 'id'>"
    resolver.fields(type, "dto.ts").should eq(["id"])
    resolver.field_metadata("Record<string, unknown>", "dto.ts").should be_empty
    before = GC.stats.total_bytes
    400.times do
      resolver.field_metadata(type, "dto.ts").keys.should eq(["id"])
      resolver.field_metadata("Record<string, unknown>", "dto.ts").should be_empty
    end
    (GC.stats.total_bytes - before).should be < 2 * 1024 * 1024
  end

  it "isolates returned DTO schemas from the parsed module tables" do
    source = %q(enum Role { Reader = 'read', Writer = 'write' } class Input { role: Role; roles: Role[] })
    resolver = Noir::TsDtoResolver.new { |_| source }
    metadata = resolver.field_metadata("Input", "dto.ts")
    metadata["role"][0].not_nil!.enum_values.not_nil!.clear
    metadata["roles"][0].not_nil!.items.not_nil!.enum_values.not_nil!.clear
    fresh = resolver.field_metadata("Input", "dto.ts")
    fresh["role"][0].not_nil!.enum_values.should eq(%w[read write])
    fresh["roles"][0].not_nil!.items.not_nil!.enum_values.should eq(%w[read write])
  end

  it "reuses complex member schemas without caching recursion cutoffs" do
    source = %q(class Input { values: Array<'a' | 'b' | null> } type A = B; type B = C; type C = D; type D = E; type E = F; type F = G; type G = H; type H = I; type I = string; class Deep { a: A; i: I })
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.field_metadata("Input", "dto.ts")
    before = GC.stats.total_bytes
    400.times { resolver.field_metadata("Input", "dto.ts")["values"][0].not_nil!.items.not_nil!.nullable.should be_true }
    (GC.stats.total_bytes - before).should be < 2 * 1024 * 1024
    resolver.field_metadata("Deep", "dto.ts")["i"][0].not_nil!.data_type.should eq("string")
  end

  it "shares resolved metadata origins across deep repeated lookups" do
    source = "class Base { id: string; active?: boolean }" + (0...20).map { |i| "class D#{i} extends #{i == 0 ? "Base" : "D#{i - 1}"} {}" }.join
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.field_metadata("D19", "dto.ts")
    before = GC.stats.total_bytes
    1000.times { resolver.field_metadata("D19", "dto.ts")["active"][1].should be_false }
    (GC.stats.total_bytes - before).should be < 2 * 1024 * 1024
  end

  it "coalesces concurrent module reads including unreadable modules" do
    [false, true].each do |unreadable|
      reads = 0
      resolver = Noir::TsDtoResolver.new do |_|
        reads += 1
        Fiber.yield
        raise IO::Error.new("unreadable") if unreadable
        "class Input { id: string }"
      end
      done = Channel(Array(String)?).new
      12.times { spawn { done.send(resolver.fields("Input", "dto.ts")) } }
      12.times { done.receive.should eq(unreadable ? nil : ["id"]) }
      reads.should eq(1)
    end
  end

  it "resolves immutable raw Zod shapes through forward aliases" do
    source = "const Schema = z.object(alias); const alias = fields; const fields = { id: z.string(), active: z.boolean() } as const; class Input extends createZodDto(Schema) {}"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(%w[id active])
    dynamic = "let fields = { stale: s }; fields = runtime(); const Input = z.object(fields)"
    Noir::TsDtoResolver.new { |_| dynamic }.fields("Input", "dto.ts").should be_nil
  end

  it "expands raw DTO shape spreads with bounded repeated fanout" do
    source = "const s0 = { first: s };" + (0...14).map { |i| "const s#{i + 1} = { ...s#{i}, ...s#{i}, ...s#{i} };" }.join + "const Input = z.object({ ...s14, last: s });"
    before = GC.stats.total_bytes
    Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should eq(%w[first last])
    (GC.stats.total_bytes - before).should be < 2 * 1024 * 1024
    cycle = "const shape = { ...shape, own: s }; const Input = z.object(shape)"
    Noir::TsDtoResolver.new { |_| cycle }.fields("Input", "dto.ts").should be_nil
  end

  it "reads Zod shape projections without spreading schema instances or arbitrary objects" do
    source = "const Base = z.object({ id: s, secret: s }); const raw = Base.pick({ id: true }).shape; const Input = z.object({ ...raw, own: s });"
    Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should eq(%w[own id])
    ["const cfg = { shape: { wrong: s } }; const Input = z.object(cfg.shape)", "const Base = z.object({ wrong: s }); const Input = z.object({ ...Base })"].each do |fake|
      Noir::TsDtoResolver.new { |_| fake }.fields("Input", "dto.ts").should be_nil
    end
  end

  it "keeps wide DTO schema field collection linear in allocations" do
    fields = (0...1200).map { |i| "f#{i}: z.string()" }.join(',')
    source = "const Input = z.object({#{fields}})"
    before = GC.stats.total_bytes
    result = Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").not_nil!
    result.size.should eq(1200)
    result.first.should eq("f0")
    result.last.should eq("f1199")
    (GC.stats.total_bytes - before).should be < 2 * 1024 * 1024
  end

  it "extends DTO schemas with named and projected raw shapes" do
    source = "const Base = z.object({ id: s }); const Extra = z.object({ name: s }); const fields = Extra.shape; const Input = Base.safeExtend(fields).extend({ active: s });"
    Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should eq(%w[active id name])
    dynamic = "const Base = z.object({ id: s }); const Input = Base.extend(runtime())"
    Noir::TsDtoResolver.new { |_| dynamic }.fields("Input", "dto.ts").should be_nil
  end

  it "combines keys of merged, intersected, and alternative DTO schemas" do
    source = "const Base = z.object({ id: s }); const Other = z.object({ id: s, name: s }); const Input = Base.merge(Other).and(z.object({ active: s })).or(z.object({ legacy: s }));"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(%w[active legacy id name])
    resolver.fields("Base", "dto.ts").should eq(["id"])
  end

  it "reads DTO union tuples and intersection constructors" do
    source = "const A = z.object({ kind: s, a: s }); const B = z.object({ kind: s, b: s }); const members = [A, B] as const; const Input = z.discriminatedUnion('kind', members); const Both = z.intersection(A, B);"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(%w[kind a b])
    resolver.fields("Both", "dto.ts").should eq(%w[kind a b])
  end

  it "honors boolean DTO masks and later overrides across spreads" do
    source = "const id = true; const baseMask = { id, name: true }; const mask = { ...baseMask, name: false }; const Base = z.object({ id: s, name: s }); const Input = Base.pick(mask); const Omitted = Base.omit(mask);"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(["id"])
    resolver.fields("Omitted", "dto.ts").should eq(["name"])
    dynamic = "const Base = z.object({ id: s }); const Input = Base.pick({ id: runtime() })"
    Noir::TsDtoResolver.new { |_| dynamic }.fields("Input", "dto.ts").should be_nil
  end

  it "binds Zod constructor namespaces and excludes local lookalikes" do
    ["import { z as schema } from 'zod'; const Input = schema.object({ id: s })", "import * as lib from 'zod/v4'; const Input = lib.z.strictObject({ id: s })", "const schema = require('zod'); const Input = schema.object({ id: s })"].each do |source|
      Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should eq(["id"])
    end
    ["const z = { object: runtime }; const Input = z.object({ wrong: s })", "import { z } from './custom'; const Input = z.object({ wrong: s })"].each do |source|
      Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should be_nil
    end
  end
  it "keeps input fields through Zod metadata and presence combinators" do
    source = "const Input = z.object({ id: s }).brand<'Tag'>().prefault({ id: 'x' }).catch({ id: 'fallback' }).nonoptional().loose().catchall(s).check(validate).overwrite(value => value);"
    Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should eq(["id"])
  end

  it "proves transparent single-parameter arrow schema wrappers" do
    source = "const keep = schema => schema.refine(validate); const Input = keep(z.object({ id: s }));"
    Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should eq(["id"])
    raw = "const make = fields => z.object(fields); const fields = { id: s }; const Input = make(fields);"
    Noir::TsDtoResolver.new { |_| raw }.fields("Input", "dto.ts").should eq(["id"])
  end

  it "unwraps asserted wrapper results and returned class factories" do
    source = "const keep = (schema: S) => (((schema as S).refine(validate))); const Input = keep(z.object({ id: s })); function make() { class Page { page: number } return (Page as typeof Page); } class Paged extends make() {}"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(["id"])
    resolver.fields("Paged", "dto.ts").should eq(["page"])
  end

  it "does not prove wrappers whose parameter is reassigned in an initializer" do
    source = "function replace(schema) { const ignored = (schema = runtime()); return schema; } const Input = replace(z.object({ wrong: s }));"
    Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should be_nil
    source = "function keep(schema) { const unrelated = settings.schema; return schema; } const Input = keep(z.object({ id: s }));"
    Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should eq(["id"])
  end

  it "does not confuse asynchronous factories with immediate DTO values" do
    wrapper = "const keep = async schema => schema; const Input = keep(z.object({ wrong: s }));"
    Noir::TsDtoResolver.new { |_| wrapper }.fields("Input", "dto.ts").should be_nil
    factory = "async function make() { class Page { wrong: string } return Page; } class Input extends make() {}"
    Noir::TsDtoResolver.new { |_| factory }.fields("Input", "dto.ts").should be_nil
  end

  it "retains a single object shape behind nullish and NonNullable wrappers" do
    source = "interface Item { id: string } type Input = Item | null | undefined; type Present = NonNullable<Item | (null)>;"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(["id"])
    resolver.fields("Present", "dto.ts").should eq(["id"])
    resolver.fields("Item | External | null", "dto.ts").should be_nil
  end

  it "resolves finite key type aliases in named and inline projections" do
    source = %q(interface Base { id: string; name: string; secret: string } type Input = Pick<Base, Keys>; type Keys = 'id' | Alias; type Alias = 'name';)
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(%w[id name])
    resolver.fields("Omit<Base, Keys>", "dto.ts").should eq(["secret"])
  end

  it "keeps generic type parameters scoped to their own declarations" do
    source = "interface Base { id: string } type Unsafe<Partial> = Partial<Base>; type Safe = Partial<Base>; type T = string; class Input<T> { value: T; values: Array<T> } class Plain { value: T }"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Unsafe", "dto.ts").should be_nil
    resolver.fields("Safe", "dto.ts").should eq(["id"])
    resolver.field_metadata("Input", "dto.ts")["value"][0].should be_nil
    resolver.field_metadata("Input", "dto.ts")["values"][0].not_nil!.items.should be_nil
    resolver.field_metadata("Plain", "dto.ts")["value"][0].not_nil!.data_type.should eq("string")
  end

  it "keeps local values and destructuring from borrowing global DTO literals" do
    source = "let key = runtime(); enum Keys { Other = 'other' } class Input { [key]: string; [Keys.Id]: string }"
    resolver = Noir::TsDtoResolver.new({"key" => "borrowed", "Keys.Id" => "borrowed"}) { |_| source }
    resolver.fields("Input", "dto.ts").should be_nil
    destructured = "const { z } = custom; const Input = z.object({ wrong: s })"
    Noir::TsDtoResolver.new { |_| destructured }.fields("Input", "dto.ts").should be_nil
  end

  it "does not resolve generic aliases through unrelated module type names" do
    source = %q(type K = 'secret'; type Keys<K = 'id'> = K; interface Base { id: string; secret: string } type Input = Pick<Base, Keys>; class Request { key: Keys })
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should be_nil
    resolver.field_metadata("Request", "dto.ts")["key"][0].should be_nil
    factory = "type T = string; const make = <T>() => { class Page { value: T } return Page; }; class Input extends make<number>() {}"
    Noir::TsDtoResolver.new { |_| factory }.field_metadata("Input", "dto.ts")["value"][0].should be_nil
  end

  it "excludes generator fields and inferred constructor callbacks" do
    source = "class Input { generator = function* () { yield 1 }; own: string; constructor(public callback = () => 1, public value = 42) {} }"
    Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should eq(%w[own value])
  end

  it "retains anonymous default DTO classes and class-valued bindings" do
    table = Noir::TsDtoModule.parse("export default class { id: string; }", "dto.ts")
    name = table.exports["default"].name
    table.declarations[name].fields.should eq(["id"])
    source = "const Input = class { active: boolean; };"
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(["active"])
    resolver.field_metadata("Input", "dto.ts")["active"][0].not_nil!.data_type.should eq("boolean")
  end

  it "keeps reopened dictionary interfaces opaque in every declaration order" do
    ["interface Input { id: string } interface Input { [key: string]: unknown }", "interface Input { [key: string]: unknown } interface Input { id: string }"].each do |source|
      resolver = Noir::TsDtoResolver.new { |_| source }
      resolver.fields("Input", "dto.ts").should be_nil
      resolver.field_metadata("Input", "dto.ts").should be_empty
    end
  end

  it "links imported DTOs, anonymous defaults, and schemas in a registered project" do
    root = File.expand_path("spec/functional_test/fixtures/typescript/nestjs_dto_precision/src")
    locator = CodeLocator.instance
    locator.clear_all
    Noir::JSHandlerResolver.reset
    begin
      %w[models.ts schema.ts items.controller.ts].each do |name|
        file = File.join(root, name)
        locator.register_file(file, File.read(file))
      end
      resolver = Noir::TsDtoResolver.new { |file| locator.read_source(file) || "" }
      controller = File.join(root, "items.controller.ts")
      resolver.fields("SearchQuery", controller).should eq(%w[state x-id tags])
      resolver.fields("CreateInput", controller).should eq(%w[name active])
      resolver.fields("CursorInput", controller).should eq(%w[cursor role])
      metadata = resolver.field_metadata("SearchQuery", controller)
      metadata["tags"][0].not_nil!.items.not_nil!.nullable.should be_true
      metadata["x-id"][1].should be_false
      resolver.field_metadata("CursorInput", controller)["role"][0].not_nil!.enum_values.should eq(%w[reader writer])
    ensure
      locator.clear_all
      Noir::JSHandlerResolver.reset
    end
  end

  it "bounds deeply nested namespace references without recursive stack growth" do
    deep = (0...4096).map { |i| "N#{i}" }.join('.')
    resolver = Noir::TsDtoResolver.new { |_| "type Input = #{deep};" }
    resolver.fields("Input", "dto.ts").should be_nil
    normal = (0...32).map { |i| "N#{i}" }.join('.')
    schema = Noir::TsTypeSchema.parse(normal, Set(String).new) do |name|
      ParamSchema.new("string") if name == normal
    end
    schema.not_nil!.data_type.should eq("string")
  end
  it "does not report numeric property keys with unsafe JavaScript precision" do
    source = "class Input { [0x20000000000001]: string }"
    Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should be_nil
    source = "class Input { large: 0x20000000000001 }"
    schema = Noir::TsDtoResolver.new { |_| source }.field_metadata("Input", "dto.ts")["large"][0].not_nil!
    schema.enum_values.should eq([9_007_199_254_740_992.0])
    tiny = "class Input { [1e-7]: string }"
    Noir::TsDtoResolver.new { |_| tiny }.fields("Input", "dto.ts").should be_nil
  end

  it "projects wide typed DTO shapes without changing member order or the original" do
    fields = (0...2400).map { |i| "field#{i}" }
    members = fields.to_h { |name| {name, Noir::TsDtoModule::Member.new("string", nil, nil)} }
    shape = Noir::TsDtoModule::Shape.new(fields, members: members)
    selected = fields.each_with_index.compact_map { |name, i| name if i.even? }.to_a
    projection = shape.select_keys(selected, true)
    projection.fields.should eq(selected)
    projection.members.keys.should eq(selected)
    shape.members.size.should eq(2400)
    projection.select_keys(selected.first(100), false).fields.should eq(selected[100..])
  end

  it "flattens unlabeled rest arrays and tuple aliases into element metadata" do
    source = "type Numbers = [number, ...number[]]; class Input { tuple: readonly [string, ...number[]]; tail: [boolean, ...Numbers] }"
    metadata = Noir::TsDtoResolver.new { |_| source }.field_metadata("Input", "dto.ts")
    metadata["tuple"][0].not_nil!.items.not_nil!.types.should eq(%w[string number])
    metadata["tail"][0].not_nil!.items.not_nil!.types.should eq(%w[boolean number])
  end
end
