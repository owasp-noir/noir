require "spec"
require "../../../src/miniparsers/ts_contract_extractor"

private def request_keys(schema : String, prelude = "")
  source = <<-TS
    import { Schema as S } from 'effect'
    #{prelude}
    HttpApiEndpoint.post('save', '/save').setPayload(#{schema})
    TS
  routes = Noir::TSContractExtractor.effect(source, "fields.ts")
  routes.size.should eq(1)
  routes.first.params.map { |name, kind| kind.should eq("json"); name }.sort!
end

describe "Effect encoded request fields" do
  base = "const Base = S.Struct({ title: S.String, draft: S.Boolean, count: S.Number })"
  renamed = "const User = S.Struct({ id: S.propertySignature(S.String).pipe(S.fromKey('user_id')), name: S.String })"

  it "selects only the named struct fields" do
    request_keys("Base.pick('title', 'count')", base).should eq(["count", "title"])
  end

  it "omits the named struct fields" do
    request_keys("Base.omit('count', 'draft')", base).should eq(["title"])
  end

  it "applies piped pick to the schema on the left" do
    request_keys("Base.pipe(S.pick('count'))", base).should eq(["count"])
  end

  it "applies piped omit before other annotations" do
    request_keys("Base.pipe(S.omit('draft'), S.annotations({title:'Test'}))", base).should eq(["count", "title"])
  end

  it "resolves static projection keys and skips unknown picks" do
    request_keys("Base.pick(key, unknown)", base + "; const key = 'ti' + 'tle'").should eq(["title"])
  end

  it "keeps a zero-key pick empty" do
    request_keys("Base.pick()", base).should be_empty
  end

  it "reads a tuple spread in a selector" do
    request_keys("Base.omit(...keys)", base + "; const keys = ['title','draft'] as const").should eq(["count"])
  end

  it "does not interpret lookalike pipe functions as selectors" do
    request_keys("Base.pipe(other.pick('count'))", base).should eq(["count", "draft", "title"])
  end

  it "expands struct fields into a larger request" do
    request_keys("S.Struct({ ...Base.fields, tag: S.String })", base).should eq(["count", "draft", "tag", "title"])
  end

  it "resolves aliases of projected field maps" do
    request_keys("S.Struct(cols)", base + "; const cols = Base.pick('title').fields").should eq(["title"])
  end

  it "ignores unrelated objects with a fields property" do
    request_keys("S.Struct({ ...other.fields, q: S.String })", "const other = { fields: { stale: S.String } }").should eq(["q"])
  end

  it "combines both operands of Schema extend" do
    request_keys("S.extend(Base, S.Struct({ note: S.String }))", base).should eq(["count", "draft", "note", "title"])
  end

  it "combines a piped extension with a projection" do
    request_keys("Base.pipe(S.extend(S.Struct({ note: S.String })), S.pick('note', 'title'))", base).should eq(["note", "title"])
  end

  it "appends the fields assigned by an Effect 4 pipeline" do
    request_keys("Base.pipe(S.fieldsAssign({ note: S.String }))", base).should eq(["count", "draft", "note", "title"])
  end

  it "reads a property signature fromKey annotation" do
    request_keys("User", renamed).should eq(["name", "user_id"])
  end

  it "reads the data-first form of fromKey" do
    request_keys("S.Struct({ id: S.fromKey(S.propertySignature(S.String), 'user_id') })").should eq(["user_id"])
  end

  it "resolves aliased property signatures and constant wire names" do
    prelude = "const key = 'x-' + 'token'; const auth = S.optional(S.String).pipe(S.fromKey(key))"
    request_keys("S.Struct({ auth })", prelude).should eq(["x-token"])
  end

  it "selects by the decoded key before reporting the encoded name" do
    request_keys("User.pick('id')", renamed).should eq(["user_id"])
  end

  it "overwrites a renamed field when spreading a base shape" do
    request_keys("S.Struct({ ...User.fields, id: S.String })", renamed).should eq(["id", "name"])
  end

  it "keeps a renamed field when the spread wins" do
    request_keys("S.Struct({ id: S.String, ...User.fields })", renamed).should eq(["name", "user_id"])
  end

  it "does not leak a decoded name for a dynamic fromKey" do
    request_keys("S.Struct({ id: S.optional(S.String).pipe(S.fromKey(resolve())), q: S.String })").should eq(["q"])
  end

  it "ignores fromKey on a foreign module" do
    request_keys("S.Struct({ id: S.optional(S.String).pipe(other.fromKey('wrong')) })").should eq(["id"])
  end

  it "preserves unmapped keys and ignores absent encodeKeys entries" do
    request_keys("Base.pipe(S.encodeKeys({ draft:'is_draft', ghost:'wrong' }))", base).should eq(["count", "is_draft", "title"])
  end

  it "uses the winning mapping and resolves computed property names" do
    prelude = base + "; const k='count'; const old={count:'old'}; const map={ ...old, [k]:'total' }"
    request_keys("Base.pipe(S.encodeKeys(map))", prelude).should eq(["draft", "title", "total"])
  end

  it "drops only a field whose external key is unknown" do
    request_keys("Base.pipe(S.encodeKeys({ title: dynamic() }))", base).should eq(["count", "draft"])
  end

  it "does not apply another module's encodeKeys" do
    request_keys("Base.pipe(other.encodeKeys({title:'wrong'}))", base).should eq(["count", "draft", "title"])
  end

  it "keeps the encoded side of a decode-only rename" do
    request_keys("Base.pipe(S.rename({count:'total'}))", base).should eq(["count", "draft", "title"])
  end

  it "includes the encoded discriminator of a tagged struct" do
    request_keys("S.TaggedStruct('Add', { sku: S.String })").should eq(["_tag", "sku"])
  end

  it "reads a tagged class's second argument without its annotations" do
    request_keys("Body", "class Body extends S.TaggedClass<Body>()('Create', { title: S.String }, {description:'ignored'}) {}").should eq(["_tag", "title"])
  end

  it "extracts only the payload and tag of a tagged request" do
    prelude = "class Job extends S.TaggedRequest<Job>()('Job', { payload: { task: S.String }, success: S.String, failure: S.String }) {}"
    request_keys("Job", prelude).should eq(["_tag", "task"])
  end

  it "combines tagged alternatives without duplicating the discriminator" do
    request_keys("S.Union([S.TaggedStruct('A', {a:S.String}), S.TaggedStruct('B',{b:S.String})])").should eq(["_tag", "a", "b"])
  end

  it "does not report a foreign Struct constructor" do
    request_keys("Other.Struct({ ghost: S.String })", "import * as Other from 'other'").should be_empty
  end

  it "ignores a type-only Schema import" do
    request_keys("T.Struct({ ghost: S.String })", "import type { Schema as T } from 'effect'").should be_empty
  end

  it "rejects a shadowed schema module" do
    source = "import {Schema} from 'effect'; function f(Schema) { return HttpApiEndpoint.post('x','/x').setPayload(Schema.Struct({ghost:x})) }"
    Noir::TSContractExtractor.effect(source, "a.ts").first.params.should be_empty
  end

  it "supports a namespace import from effect Schema" do
    request_keys("T.TaggedStruct('A',{a:T.String})", "import * as T from 'effect/Schema'").should eq(["_tag", "a"])
  end

  it "keeps cached projections independent across locations" do
    source = "import {Schema as S} from 'effect'; #{base}; HttpApiEndpoint.post('x','/x').setPayload(Base.pick('title')).setHeaders(Base.omit('title'))"
    Noir::TSContractExtractor.effect(source, "a.ts").first.params.sort.should eq([{"count", "header"}, {"draft", "header"}, {"title", "json"}])
  end

  it "keeps wire names in the correct v4 request locations" do
    source = "HttpApiEndpoint.post('x','/x',{query: Schema.Struct({page:S}).pipe(Schema.encodeKeys({page:'p'})), headers: Schema.Struct({token:S}).pipe(Schema.encodeKeys({token:'x-token'}))})"
    Noir::TSContractExtractor.effect(source, "a.ts").first.params.should eq([{"p", "query"}, {"x-token", "header"}])
  end

  it "does not leak nested properties into the request" do
    request_keys("S.Struct({ user: User, meta: S.Struct({ ...User.fields }) })", renamed).should eq(["meta", "user"])
  end

  it "bounds cyclic field spreads without losing siblings" do
    request_keys("Loop", "const Loop = S.Struct({ ...Loop.fields, item:S.String })").should eq(["item"])
  end

  it "preserves a schema from the root Effect namespace" do
    request_keys("Fx.Schema.Struct({q:S.String})", "import * as Fx from 'effect'").should eq(["q"])
  end

  it "keeps an immutable CommonJS namespace" do
    request_keys("Fx.Schema.Struct({q:S.String})", "const Fx = require('effect')").should eq(["q"])
  end

  it "keeps legacy standalone schema imports" do
    request_keys("T.Struct({q:T.String})", "import * as T from '@effect/schema/Schema'").should eq(["q"])
  end

  it "does not expose endpoint constructors on the schema package" do
    source = "import * as Fx from 'effect'; Fx.HttpApiEndpoint.get('ghost','/ghost')"
    Noir::TSContractExtractor.effect(source, "a.ts").should be_empty
  end

  it "rejects foreign tagged classes" do
    request_keys("Ghost", "class Ghost extends Other.TaggedClass()('Ghost',{ignored:S.String}) {}").should be_empty
  end

  it "does not expand mutable aliases of field maps" do
    request_keys("S.Struct({ ...cols, keep:S.String })", base + "; let cols = Base.fields; cols = load()").should eq(["keep"])
  end

  it "preserves both encodings of a union with a shared decoded name" do
    request_keys("S.Union([Base.pipe(S.encodeKeys({draft:'hidden'})), Base])", base).should eq(["count", "draft", "hidden", "title"])
  end

  it "does not lose projected fields through a metadata pipeline" do
    request_keys("Base.omit('draft').pipe(S.annotations({title:'Label'}))", base).should eq(["count", "title"])
  end

  it "filters an Effect 4 field map with Struct pick" do
    request_keys("Base.mapFields(Struct.pick(['count']))", "import { Struct } from 'effect'; " + base).should eq(["count"])
  end

  it "supports omit through an aliased Struct namespace" do
    prelude = "import * as F from 'effect/Struct'; " + base + "; const keys = ['title','draft'] as const"
    request_keys("Base.mapFields(F.omit(keys))", prelude).should eq(["count"])
  end

  it "does not apply an untrusted mapFields selector" do
    request_keys("Base.mapFields(other.pick(['count']))", base).should eq(["count", "draft", "title"])
  end

  it "retains both the parent and child schema class fields" do
    prelude = "class Body extends S.Class<Body>('Body')({ title: S.String }) {} class Item extends Body.extend<Item>('Item')({ code: S.Number }) {}"
    request_keys("Item", prelude).should eq(["code", "title"])
  end

  it "retains keys from a nested property signature pipeline" do
    request_keys("S.Struct({ id:S.optional(S.String).pipe(S.fromKey('uid')).pipe(S.annotations({title:'Id'})) })").should eq(["uid"])
  end

  it "does not conflate aliases of different cached key maps" do
    prelude = renamed + "; const A = User.pick('id'); const B = User.omit('id')"
    request_keys("S.Struct({ ...A.fields, ...B.fields })", prelude).should eq(["name", "user_id"])
  end

  it "resolves a repeated spread graph within the schema visit limit" do
    graph = (1..6).map { |i| "const T#{i} = S.Struct({ #{"...T#{i - 1}.fields, " * 6}q#{i}: S.String })" }.join("; ")
    request_keys("T6", "const T0 = S.Struct({ q0:S.String }); " + graph).size.should eq(7)
  end

  it "keeps all keys across sixteen derived structs" do
    graph = (1..16).map { |i| "const T#{i} = S.Struct({ ...T#{i - 1}.fields, ...T#{i - 1}.fields, q#{i}: S.String })" }.join("; ")
    request_keys("T16", "const T0 = S.Struct({ q0:S.String }); " + graph).size.should eq(17)
  end

  it "treats a raw fields property as form data" do
    source = "const Base = Schema.Struct({q: S}); HttpApiEndpoint.post('x','/x',{payload:Base.fields})"
    Noir::TSContractExtractor.effect(source, "a.ts").first.params.should eq([{"q", "form"}])
  end

  it "keeps a wrapped fields property as JSON" do
    source = "const Base = Schema.Struct({q: S}); HttpApiEndpoint.post('x','/x',{payload:Schema.Struct(Base.fields)})"
    Noir::TSContractExtractor.effect(source, "a.ts").first.params.should eq([{"q", "json"}])
  end

  it "does not expand a spread schema as its fields" do
    request_keys("S.Struct({ ...User, title:S.String })", renamed).should eq(["title"])
  end

  it "does not read an unrelated class factory from a plain record" do
    request_keys("Body", "const other = { ghost:S.String }; class Body extends other.extend('Body')({ hidden:S.String }) {}").should be_empty
  end

  it "does not trust type-only field mapping helpers" do
    request_keys("Base.mapFields(F.pick(['count']))", "import type { Struct as F } from 'effect'; " + base).should eq(["count", "draft", "title"])
  end
end
