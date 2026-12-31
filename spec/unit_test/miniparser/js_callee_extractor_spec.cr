require "../../spec_helper"
require "../../../src/miniparsers/js_callee_extractor"

describe Noir::JSCalleeExtractor do
  it "attaches route callees under the same decoded static path as the route lexer" do
    source = %q(app.get('/\uD83D\uDE80', () => loadRocket());)
    callees = Noir::JSCalleeExtractor.callees_for_routes(source, "rocket.ts")
    callees[Noir::JSCalleeExtractor.route_key("GET", "/🚀", 1)].map(&.[0]).should eq(["loadRocket"])
  end
  it "does not duplicate receiver calls for fluent method invocations" do
    source = <<-JS
      app.post('/users/:id', async (req, res) => {
        await serviceFactory().save(req.body)
        res.send(await loadProfile())
      })
      JS

    callees = Noir::JSCalleeExtractor.callees_for_routes(source, "app.js")
    route_callees = callees[Noir::JSCalleeExtractor.route_key("POST", "/users/:id", 1)]
    route_callees.map(&.[0]).should eq([
      "serviceFactory().save",
      "res.send",
      "loadProfile",
    ])
  end

  it "keys multiline chained route callees by the call start line" do
    source = <<-JS
      app
        .get('/split', async (req, res) => {
          return res.json(await loadSplit())
        })
      JS

    callees = Noir::JSCalleeExtractor.callees_for_routes(source, "app.js")
    route_callees = callees[Noir::JSCalleeExtractor.route_key("GET", "/split", 1)]
    route_callees.map(&.[0]).should eq([
      "res.json",
      "loadSplit",
    ])
    method_line_callees = callees[Noir::JSCalleeExtractor.route_key("GET", "/split", 2)]
    method_line_callees.map(&.[0]).should eq(route_callees.map(&.[0]))
  end

  it "extracts callees from a standalone function body with adjusted lines" do
    body = <<-JS

        const user = this.usersService.create(dto)
        AuditLog.write('create')
        return this.presenter.user(user)
      JS

    callees = Noir::JSCalleeExtractor.callees_for_function_body(body, "users.controller.ts", 10)
    callees.map { |name, _, line| {name, line} }.should eq([
      {"this.usersService.create", 11},
      {"AuditLog.write", 12},
      {"this.presenter.user", 13},
    ])
  end

  it "never reports a keyword before a paren as a callee" do
    body = <<-TS

        beforeLoad: async () => {
          if (!(await isLoggedIn())) throw redirect({ to: "/login" })
        }
      TS

    callees = Noir::JSCalleeExtractor.callees_for_function_body(body, "admin.tsx", 10)
    callees.map(&.[0]).should eq(["isLoggedIn", "redirect"])
  end

  it "reads TypeScript-only syntax inside a method body with the TypeScript grammar" do
    body = <<-TS

        const dto = input as CreateUserDto
        return this.usersService.create(dto satisfies CreateUserDto)
      TS

    callees = Noir::JSCalleeExtractor.callees_for_function_body(body, "users.controller.ts", 20)
    callees.map { |name, _, line| {name, line} }.should eq([
      {"this.usersService.create", 22},
    ])
  end

  it "extracts callees from exported handlers using the AST" do
    source = <<-JS
      export const GET = async ({ url }) => {
        const marker = "}"
        // }
        return json(loadUsers(marker))
      }

      const remove = async ({ params }) => json(deleteUser(params.id))
      export { remove as DELETE }
      JS

    get_callees = Noir::JSCalleeExtractor.callees_for_exported_function(source, "routes/+server.ts", "GET")
    get_callees.map { |name, _, line| {name, line} }.should eq([
      {"json", 4},
      {"loadUsers", 4},
    ])

    delete_callees = Noir::JSCalleeExtractor.callees_for_exported_function(source, "routes/+server.ts", "DELETE")
    delete_callees.map { |name, _, line| {name, line} }.should eq([
      {"json", 7},
      {"deleteUser", 7},
    ])

    Noir::JSCalleeExtractor.exported_function_line(source, "routes/+server.js", "GET").should eq(1)
    Noir::JSCalleeExtractor.exported_function_line(source, "routes/+server.js", "DELETE").should eq(7)
  end

  it "extracts callees from typed exported arrow handlers" do
    source = <<-TS
      import { type RequestHandler } from '@sveltejs/kit'

      export const POST: RequestHandler = async ({ request }) => {
        const body = await request.json()
        await serviceFactory().create(body)
      }
      TS

    callees = Noir::JSCalleeExtractor.callees_for_exported_function(source, "routes/+server.ts", "POST")
    callees.map { |name, _, line| {name, line} }.should eq([
      {"request.json", 4},
      {"serviceFactory().create", 5},
    ])
  end

  it "extracts callees from default Nitro/Nuxt event handlers" do
    source = <<-TS
      export default defineEventHandler((event: { foo: string, bar: number }): { ok: boolean, user: unknown } => {
        const body = await readBody(event)
        AuditLog.write(body)
        return serializeUser(body)
      })
      TS

    callees = Noir::JSCalleeExtractor.callees_for_default_event_handler(source, "server/api/users.post.ts")
    callees.map { |name, _, line| {name, line} }.should eq([
      {"readBody", 2},
      {"AuditLog.write", 3},
      {"serializeUser", 4},
    ])
  end

  it "extracts default event handlers through wrapper and handler aliases" do
    source = <<-JS
      import { defineEventHandler as h } from 'h3'

      const load = (event) => send(loadUser(event))
      const wrapped = h(load)
      export default wrapped
      JS

    callees = Noir::JSCalleeExtractor.callees_for_default_event_handler(source, "server/api/users.get.ts")
    callees.map { |name, _, line| {name, line} }.should eq([
      {"send", 3},
      {"loadUser", 3},
    ])
  end

  it "extracts default event handlers from default export clauses" do
    source = <<-JS
      export const ignored = defineEventHandler(() => ignoredCall())

      const handler = defineEventHandler((event) => {
        return send(loadUser(event))
      })

      export { handler as default }
      JS

    callees = Noir::JSCalleeExtractor.callees_for_default_event_handler(source, "server/api/users.get.ts")
    callees.map { |name, _, line| {name, line} }.should eq([
      {"send", 4},
      {"loadUser", 4},
    ])
  end

  it "extracts concise default event handler arrows" do
    source = <<-JS
      export default defineEventHandler(event => send(loadUser(event)))
      JS

    callees = Noir::JSCalleeExtractor.callees_for_default_event_handler(source, "server/api/users.get.ts")
    callees.map { |name, _, line| {name, line} }.should eq([
      {"send", 1},
      {"loadUser", 1},
    ])
  end

  it "detects event handler aliases from property assignments" do
    source = <<-JS
      const wrap = h3.defineEventHandler
      export default wrap((event) => send(loadUser(event)))
      JS

    callees = Noir::JSCalleeExtractor.callees_for_default_event_handler(source, "server/api/users.get.ts")
    callees.map { |name, _, line| {name, line} }.should eq([
      {"send", 2},
      {"loadUser", 2},
    ])
  end

  it "extracts cached default event handlers but skips unrelated default exports" do
    source = <<-JS
      function handler(event) {
        return send(loadUser(event))
      }

      export default defineCachedEventHandler(handler, { maxAge: 60 })
      JS

    callees = Noir::JSCalleeExtractor.callees_for_default_event_handler(source, "server/api/users.get.ts")
    callees.map { |name, _, line| {name, line} }.should eq([
      {"send", 2},
      {"loadUser", 2},
    ])

    Noir::JSCalleeExtractor.callees_for_default_event_handler("export default { setup() { track() } }", "server/api/users.get.ts").should be_empty
  end

  it "keys the route-callee memo on both the source and the file path" do
    Noir::ExtractionResultCache.clear_all
    source = "app.get('/a', (req, res) => { audit(req) })\n"
    first = Noir::JSCalleeExtractor.callees_for_routes(source, "one.js")
    again = Noir::JSCalleeExtractor.callees_for_routes(source, "one.js")
    other = Noir::JSCalleeExtractor.callees_for_routes(source, "two.js")

    again.should eq(first)
    first.values.flatten.map(&.[1]).uniq!.should eq(["one.js"])
    other.values.flatten.map(&.[1]).uniq!.should eq(["two.js"])
  end

  it "reads TypeScript route handlers with generics, typed params and wrappers" do
    source = <<-TS
      app.get<{ Params: P }>('/users/:id', async (req: Request<P>, res?: Response): Promise<void> => {
        const user = await repo.find!(req.params.id as string)
        this.audit!.log<User>(user)
        res!.json(user)
      })
      TS

    callees = Noir::JSCalleeExtractor.callees_for_routes(source, "routes.ts")
    callees.values.flatten.map(&.[0]).should eq(["repo.find", "this.audit.log", "res.json"])
  end

  it "resolves a SvelteKit handler wrapped in satisfies" do
    source = <<-TS
      export const GET = (async ({ url }: RequestEvent) => {
        return json(await loadUsers(url))
      }) satisfies RequestHandler
      TS

    callees = Noir::JSCalleeExtractor.callees_for_exported_function(source, "routes/+server.ts", "GET")
    callees.map(&.[0]).should eq(["json", "loadUsers"])
  end

  it "parses .tsx bodies with the TSX grammar" do
    body = <<-TSX

        const node = <Button onClick={() => track("x")} />
        return render(node)
      TSX

    callees = Noir::JSCalleeExtractor.callees_for_function_body(body, "page.tsx", 1)
    callees.map(&.[0]).should eq(["track", "render"])
  end

  it "names calls chained on constructed, awaited and asserted receivers" do
    body = <<-TS

        const u = new URL(req.url).searchParams.get('q')
        const r = new Foo().bar()
        const s = (await getThing())!.method()
        const w = (<Foo>x).run()
        const n = new Response(u)
      TS

    callees = Noir::JSCalleeExtractor.callees_for_function_body(body, "route.ts", 1)
    callees.map(&.[0]).should eq(["searchParams.get", "bar", "getThing().method", "x.run"])
  end

  it "keeps calls made inside the arguments of a named receiver chain" do
    body = <<-TS

        const rows = (await Promise.all(ids.map((id) => canView(id)))).filter(Boolean)
        a(b()).c(d())
      TS

    callees = Noir::JSCalleeExtractor.callees_for_function_body(body, "route.ts", 1)
    callees.map(&.[0]).should eq(["Promise.all().filter", "ids.map", "canView", "a().c", "b", "d"])
  end

  it "orders schema-builder chains after work calls so real calls survive the endpoint cap" do
    lines = (1..25).map { |i| "const field#{i} = z.string#{i}().min(1)" }
    lines << "await verifyBackupCode(x)"
    lines << "await streamText(y)"
    body = lines.join("\n")

    callees = Noir::JSCalleeExtractor.callees_for_function_body(body, "route.ts", 1)

    endpoint = Endpoint.new("/api/test", "POST")
    callees.each do |name, path, line|
      endpoint.push_callee(Callee.new(name, path: path, line: line))
    end

    endpoint.callees.size.should eq(Callee::MAX_PER_ENDPOINT)
    names = endpoint.callees.map(&.name)
    names.should contain("verifyBackupCode")
    names.should contain("streamText")

    verify_idx = names.index!("verifyBackupCode")
    stream_idx = names.index!("streamText")
    verify_idx.should be < stream_idx

    z_entries = names.select(&.starts_with?("z."))
    z_entries.should_not be_empty
    names.index!(z_entries.first).should be > stream_idx
  end

  it "partitions other schema builder libraries (yup, joi, valibot, typebox) after work calls" do
    body = <<-TS

        const a = z.string()
        const b = zod.string()
        const c = yup.string()
        const d = Joi.string()
        const e = joi.string()
        const f = v.string()
        const g = t.Object()
        const h = t.String()
        const i = Type.String()
        workOne()
        workTwo()
      TS

    callees = Noir::JSCalleeExtractor.callees_for_function_body(body, "route.ts", 1)
    names = callees.map(&.[0])
    names[0..1].should eq(["workOne", "workTwo"])
    names[2..-1].should eq([
      "z.string",
      "zod.string",
      "yup.string",
      "Joi.string",
      "joi.string",
      "v.string",
      "t.Object",
      "t.String",
      "Type.String",
    ])
  end

  it "does not treat plain functions like join, view, zone, or t.other as schema builders" do
    body = <<-TS

        zone.run()
        join(a, b)
        view()
        t.translate("key")
      TS

    callees = Noir::JSCalleeExtractor.callees_for_function_body(body, "route.ts", 1)
    callees.map(&.[0]).should eq([
      "zone.run",
      "join",
      "view",
      "t.translate",
    ])
  end
end
