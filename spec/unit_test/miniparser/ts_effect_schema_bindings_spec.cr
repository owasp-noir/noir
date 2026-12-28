require "spec"
require "../../../src/miniparsers/ts_contract_extractor"

private def bound_payload(value : String, declarations = "", path = "api.ts")
  source = <<-TS
    #{declarations}
    HttpApiEndpoint.post("write", "/write", { payload: #{value} })
    TS
  routes = Noir::TSContractExtractor.effect(source, path)
  routes.size.should eq(1)
  routes.first.params
end

describe "Effect schema bindings" do
  base = "const Base = Schema.Struct({ id: T, internal: T })"
  record = "import { Struct as record } from 'effect/Schema'"
  selector_import = "import { pick as select } from 'effect/Struct'"
  map = "import { encodeKeys as encode } from 'effect/Schema'"

  it "reads a named Struct constructor" do
    bound_payload("Struct({ title:T })", "import { Struct } from 'effect/Schema'").should eq([{"title", "json"}])
  end

  it "traces a renamed constructor in a JavaScript module" do
    bound_payload("record({ title:T })", record, "api.mjs").should eq([{"title", "json"}])
  end

  it "follows a wrapped constructor reference" do
    bound_payload("make({ title:T })", record + "; const make = (record as Factory)!").should eq([{"title", "json"}])
  end

  it "follows a direct method alias" do
    bound_payload("make({ title:T })", "const make = Schema.Struct").should eq([{"title", "json"}])
  end

  it "supports immutable CommonJS destructuring" do
    bound_payload("record({ title:T })", "const {Struct:record} = require('effect/Schema')", "api.cjs").should eq([{"title", "json"}])
  end

  it "resolves destructuring from an imported schema namespace" do
    prelude = "import * as S from 'effect/Schema'; const { Struct: record } = S"
    bound_payload("record({ title:T })", prelude).should eq([{"title", "json"}])
  end

  it "resolves the standalone legacy schema package" do
    bound_payload("record({ title:T })", "import { Struct as record } from '@effect/schema/Schema'").should eq([{"title", "json"}])
  end

  it "supports a named tagged constructor" do
    bound_payload("event('Create', { title:T })", "import { TaggedStruct as event } from 'effect/Schema'").should eq([{"_tag", "json"}, {"title", "json"}])
  end

  it "keeps alternatives of a named union separate from metadata" do
    prelude = "import { Union as one, Struct as record } from 'effect/Schema'"
    bound_payload("one([record({a:T}), record({b:T})], { mode:'oneOf' })", prelude).should eq([{"a", "json"}, {"b", "json"}])
  end

  it "combines variadic members of a named union" do
    bound_payload("one(Schema.Struct({a:T}),Schema.Struct({b:T}))", "const one = Schema.Union").should eq([{"a", "json"}, {"b", "json"}])
  end

  it "reads an aliased schema class factory" do
    prelude = "import { Class as model } from 'effect/Schema'; class Item extends model<Item>('Item')({ title:T }) {}"
    bound_payload("Item", prelude).should eq([{"title", "json"}])
  end

  it "resolves an imported tagged class" do
    prelude = "import { TaggedClass as model } from 'effect/Schema'; class Item extends model<Item>()('Item', { title:T }) {}"
    bound_payload("Item", prelude).should eq([{"_tag", "json"}, {"title", "json"}])
  end

  it "projects a record created with an imported constructor" do
    bound_payload("record({ id:T, internal:T }).pick('id')", record).should eq([{"id", "json"}])
  end

  it "resolves the fields of a constructor alias" do
    bound_payload("Schema.Struct({ ...Data.fields, name:T })", record + "; const Data = record({ id:T })").should eq([{"id", "json"}, {"name", "json"}])
  end

  it "applies a named Struct utility in mapFields" do
    bound_payload("Base.mapFields(select(['id']))", selector_import + "; " + base).should eq([{"id", "json"}])
  end

  it "resolves a shared field selector" do
    prelude = base + "; const hide = Struct.omit(['internal'])"
    bound_payload("Base.mapFields(hide)", prelude).should eq([{"id", "json"}])
  end

  it "applies a shared encoding step after projection" do
    prelude = base + "; const hide = Struct.omit(['internal']); const encode = Schema.encodeKeys({id:'uid'})"
    bound_payload("Base.mapFields(hide).pipe(encode)", prelude).should eq([{"uid", "json"}])
  end

  it "supports a named encodeKeys helper" do
    bound_payload("Base.pipe(encode({id:'uid'}))", map + "; " + base).should eq([{"uid", "json"}, {"internal", "json"}])
  end

  it "resolves a destructured encoding step" do
    bound_payload("Base.pipe(encode({id:'uid'}))", base + "; const {encodeKeys: encode} = Schema").should eq([{"uid", "json"}, {"internal", "json"}])
  end

  it "reads Effect 3 pick aliases in pipe" do
    bound_payload("Base.pipe(trim('id'))", "import { pick as trim } from 'effect/Schema'; " + base).should eq([{"id", "json"}])
  end

  it "follows immutable aliases of a constructed omit step" do
    bound_payload("Base.pipe(b)", base + "; const a = Schema.omit('internal'); const b = a").should eq([{"id", "json"}])
  end

  it "keeps the order of aliased pipeline steps" do
    prelude = base + "; const add = Schema.fieldsAssign({other:T}); const rename = Schema.encodeKeys({other:'added'})"
    bound_payload("Base.pipe(add, rename)", prelude).should eq([{"id", "json"}, {"internal", "json"}, {"added", "json"}])
  end

  it "reads a data-first imported fromKey" do
    bound_payload("Schema.Struct({id:wire(Schema.optional(T),'uid')})", "import {fromKey as wire} from 'effect/Schema'").should eq([{"uid", "json"}])
  end

  it "reads a saved property signature transformation" do
    bound_payload("Schema.Struct({id:Schema.optional(T).pipe(step)})", "const step = Schema.fromKey('uid')").should eq([{"uid", "json"}])
  end

  it "keeps renamed override keys through imported schema extension" do
    prelude = "import { extend as combine, Struct as record } from 'effect/Schema'"
    bound_payload("combine(record({id:T}), record({name:T}))", prelude).should eq([{"id", "json"}, {"name", "json"}])
  end

  it "uses an imported form annotation" do
    prelude = "import { asFormUrlEncoded as form } from 'effect/http-api/HttpApiSchema'"
    bound_payload("Schema.Struct({q:T}).pipe(form())", prelude).should eq([{"q", "form"}])
  end

  it "uses a saved multipart annotation" do
    bound_payload("Schema.Struct({file:T}).pipe(upload)", "const upload = HttpApiSchema.asMultipart()").should eq([{"file", "form"}])
  end

  it "does not confuse a Struct utility with a schema factory" do
    bound_payload("Struct({ghost:T})", "import { Struct } from 'effect'").should be_empty
  end

  it "ignores a foreign factory even when named Struct" do
    bound_payload("Struct({ghost:T})", "import { Struct } from 'other/Schema'").should be_empty
  end

  it "ignores type-only factory imports" do
    bound_payload("record({ghost:T})", "import {type Struct as record} from 'effect/Schema'").should be_empty
  end

  it "rejects a reassigned constructor alias" do
    bound_payload("record({ghost:T})", "let record = Schema.Struct; record = other").should be_empty
  end

  it "ignores destructured functions from unrelated modules" do
    bound_payload("record({ghost:T})", "const { Struct: record } = require('foreign')").should be_empty
  end

  it "respects shadowed factory names in callbacks" do
    source = record + "; function f(record) { return HttpApiEndpoint.post('x','/x',{payload:record({ghost:T})}) }"
    Noir::TSContractExtractor.effect(source, "api.ts").first.params.should be_empty
  end

  it "respects a shadowed transform step" do
    source = base + "; const step=Schema.omit('internal'); function f(step) { return HttpApiEndpoint.post('x','/x',{payload:Base.pipe(step)}) }"
    Noir::TSContractExtractor.effect(source, "api.ts").first.params.should eq([{"id", "json"}, {"internal", "json"}])
  end

  it "does not treat Struct pick as Schema pick" do
    bound_payload("Base.pipe(select('id'))", selector_import + "; " + base).should eq([{"id", "json"}, {"internal", "json"}])
  end

  it "does not use a foreign wire annotation" do
    bound_payload("Schema.Struct({id:Schema.optional(T).pipe(wire('uid'))})", "import {fromKey as wire} from 'other'").should eq([{"id", "json"}])
  end

  it "rejects annotation aliases on a foreign module" do
    bound_payload("Schema.Struct({q:T}).pipe(form)", "const form = other.asFormUrlEncoded()").should eq([{"q", "json"}])
  end

  it "terminates cyclic operation aliases" do
    bound_payload("a({ghost:T})", "const a=b; const b=a").should be_empty
  end

  it "still checks the canonical name against conflicting imports" do
    bound_payload("Schema.Struct({ghost:T})", "import * as Schema from 'other'").should be_empty
  end

  it "does not confuse a longer identifier with a trusted module" do
    bound_payload("SchemaExtra.Struct({ghost:T})").should be_empty
  end
end

describe "Effect schema binding review" do
  it "preserves an encoding through a second metadata pipeline" do
    prelude = "const Form = Schema.Struct({q:T}).pipe(HttpApiSchema.asFormUrlEncoded())"
    bound_payload("Form.pipe(Schema.annotate({title:'Q'}))", prelude).should eq([{"q", "form"}])
  end

  it "allows a later JSON annotation to replace a form encoding" do
    prelude = "const Form = Schema.Struct({q:T}).pipe(HttpApiSchema.asMultipart()); const json = HttpApiSchema.asJson()"
    bound_payload("Form.pipe(json)", prelude).should eq([{"q", "json"}])
  end

  it "ignores a shadowed imported mapping function" do
    source = "import { encodeKeys as enc } from 'effect/Schema'; function f(enc) { return HttpApiEndpoint.post('x','/x',{ payload:Schema.Struct({id:T}).pipe(enc({id:'uid'})) }) }"
    Noir::TSContractExtractor.effect(source, "api.ts").first.params.should eq([{"id", "json"}])
  end

  it "resolves an asserted factory at its invocation" do
    bound_payload("(Schema.Struct as Factory)({ title:T })").should eq([{"title", "json"}])
  end

  it "supports a CommonJS destructured field selector" do
    prelude = "const { omit: hide } = require('effect/Struct')"
    bound_payload("Schema.Struct({id:T,internal:T}).mapFields(hide(['internal']))", prelude, "api.cjs").should eq([{"id", "json"}])
  end

  it "uses the imported param helper in a tagged path" do
    source = %q(import {param as path} from '@effect/platform/HttpApiSchema'; HttpApiEndpoint.get('x')`/x/${path('id', T)}`)
    Noir::TSContractExtractor.effect(source, "a.ts").map(&.path).should eq(["/x/:id"])
  end

  it "keeps the optional marker of a named path helper" do
    source = %q(import {optional as opt} from 'effect/Schema'; HttpApiEndpoint.get('x')`/x/${HttpApiSchema.param('id', opt(T))}`)
    Noir::TSContractExtractor.effect(source, "a.ts").map(&.path).should eq(["/x/:id?"])
  end

  it "uses an ordinal for directly imported primitive schemas" do
    source = %q(import {String as text, UUID} from 'effect/Schema'; HttpApiEndpoint.get('x')`/x/${text}/${UUID}`)
    Noir::TSContractExtractor.effect(source, "a.ts").map(&.path).should eq(["/x/:0/:1"])
  end

  it "uses an ordinal for a destructured primitive schema" do
    source = %q(const {NumberFromString: num} = Schema; HttpApiEndpoint.get('x')`/x/${num}`)
    Noir::TSContractExtractor.effect(source, "a.ts").map(&.path).should eq(["/x/:0"])
  end

  it "keeps ordinary imported path identifiers" do
    source = %q(import {sku} from './params'; HttpApiEndpoint.get('x')`/x/${sku}`)
    Noir::TSContractExtractor.effect(source, "a.ts").map(&.path).should eq(["/x/:sku"])
  end

  it "skips a shadowed primitive schema import" do
    source = %q(import {String as text} from 'effect/Schema'; function f(text) { return HttpApiEndpoint.get('x')`/x/${text}` })
    Noir::TSContractExtractor.effect(source, "a.ts").should be_empty
  end

  it "does not use a type-only primitive schema as a runtime parameter" do
    source = %q(import type {String as text} from 'effect/Schema'; HttpApiEndpoint.get('x')`/x/${text}`)
    Noir::TSContractExtractor.effect(source, "a.ts").should be_empty
  end

  it "does not trust a param wrapper outside HttpApiSchema" do
    source = %q(import {param as path} from 'unrelated/HttpApiSchema'; HttpApiEndpoint.get('x')`/x/${path('id', T)}`)
    Noir::TSContractExtractor.effect(source, "a.ts").should be_empty
  end
end
