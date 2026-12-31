require "spec"
require "../../../src/miniparsers/elysia_extractor_ts"

private def paths(source : String) : Array(String)
  Noir::TreeSitterElysiaExtractor.extract_routes(source, path: "app.ts").map(&.path).sort!
end

describe "Elysia mounts" do
  it "reads every form that hands a request to an instance" do
    {"sub", "sub.fetch", "sub.handle", "ready", "(r) => sub.fetch(r)", "(r: Request) => sub.handle(r)"}.each do |target|
      paths("const sub = new Elysia({ prefix: '/own' }).get('/a', () => 1)\nconst ready = sub.fetch\nnew Elysia().mount('/m/*', #{target}).listen(1)").should eq(["/m/own/a"])
    end
  end

  it "keeps the written route when the mount can't be told" do
    {
      "'/m', (r) => sub.fetch(new Request(r))", "'/m', on ? sub : other", "'/:id', sub.fetch", "'m', sub.fetch",
      "path(), sub.fetch", "`/${id}`, sub.fetch", "'/', sub.fetch", "sub.fetch",
    }.each do |args|
      paths("const sub = new Elysia().get('/a', () => 1)\nnew Elysia().mount(#{args})").should eq(["/a"])
    end
  end

  it "gives no prefix to a mount below another one, which Elysia doesn't serve" do
    {
      "new Elysia().group('/g', (app) => app.mount('/m', sub.fetch))",
      "new Elysia({ prefix: '/p' }).guard({}, (app) => app.mount('/m', sub.fetch))",
      "new Elysia({ prefix: '/p' }).use(new Elysia().mount('/m', sub.fetch))",
      "const plugin = new Elysia().mount('/m', sub.fetch)\nnew Elysia({ prefix: '/p' }).use(plugin)",
    }.each do |host|
      paths("const sub = new Elysia().get('/a', () => 1)\n#{host}").should eq(["/a"])
    end
    paths("const sub = new Elysia().get('/a', () => 1)\nnew Elysia({ prefix: '/p' }).mount('/m', sub.fetch)").should eq(["/p/m/a"])
  end

  it "joins the paths of nested mounts" do
    paths(<<-TS).should eq(["/a/b/leaf", "/a/mid"])
      const leaf = new Elysia().get('/leaf', () => 1)
      const mid = new Elysia().get('/mid', () => 1).mount('/b', leaf.fetch)
      new Elysia().mount('/a', mid.fetch)
      TS
  end

  it "keeps the written route of an instance that is also served without a mount" do
    {"sub.listen(1)", "Bun.serve({ fetch: sub.fetch })", "export default { fetch: sub.fetch }", "new Elysia().use(sub)", "serve(sub)",
     "export const GET = sub.handle", "sub.onStart(() => 1).listen(1)", "Bun.serve({ fetch: (r) => sub.fetch(r) })",
     "new Elysia().all('/z', ({ request }) => sub.handle(request))"}.each do |use|
      paths("const sub = new Elysia().get('/a', () => 1)\n#{use}\nnew Elysia().mount('/m', sub.fetch)").uniq.reject("/z").should eq(["/a", "/m/a"])
    end
    paths("const sub = new Elysia().get('/a', () => 1).listen(1)\nnew Elysia().mount('/m', sub.fetch)").should eq(["/a", "/m/a"])
  end

  it "mounts on an app that is served by its `fetch`" do
    paths(<<-TS).should eq(["/m/a", "/x/b"])
      const sub = new Elysia().get('/a', () => 1)
      const make = (prefix: string) => new Elysia({ prefix }).get('/b', () => 1)
      const app = new Elysia().mount('/m', sub.fetch).use(make('/x'))
      export default { port: 3000, fetch: app.fetch }
      TS
  end

  it "gives no prefix to a mount in an app that a named handler forwards to" do
    {
      "const run = (request: Request) => sub.fetch(request)\nnew Elysia().mount('/q', run)",
      "const run = ({ request }) => sub.handle(request)\nnew Elysia({ prefix: '/p' }).all('/x', run)",
      "function run({ request }) { return sub.handle(request) }\nnew Elysia().group('/g', (app) => app.all('/x', run))",
    }.each do |host|
      paths(<<-TS).should_not contain("/m/leaf")
        const inner = new Elysia().get('/leaf', () => 1)
        const sub = new Elysia().get('/own', () => 1).mount('/m', inner.fetch)
        #{host}
        TS
    end
  end

  it "keeps the written route of an imported instance that another file serves" do
    sub = "export const sub = new Elysia().get('/a', () => 1)"
    host = "import { sub } from './sub'\nnew Elysia().mount('/m', sub.fetch, { detail: {} })"
    {
      "import { sub } from './sub'\nexport default { fetch(r) { return sub.fetch(r) } }" => ["/a", "/m/a"],
      "import { sub } from './sub'\nexport const GET = sub.handle"                       => ["/a", "/m/a"],
      "import { sub } from './sub'\nsub.onStart(() => 1).listen(1)"                      => ["/a", "/m/a"],
      "import * as all from './sub'\nall.sub.listen(1)"                                  => ["/a", "/m/a"],
      "import { sub } from './sub'\nexport { sub }"                                      => ["/m/a"],
    }.each do |other, expected|
      files = {sub, host, other}.map_with_index { |source, i| Noir::TreeSitterElysiaExtractor.scan(source, path: "#{i}.ts") }.to_a
      found = Noir::TreeSitterElysiaExtractor::Linker.new(files) { |_, specifier| files[0] if specifier == "./sub" }
      found.routes.first.map(&.path).sort!.should eq(expected)
    end
  end

  it "mounts on an app that is a module's default export" do
    paths(<<-TS).should eq(["/m/a"])
      const sub = new Elysia().get('/a', () => 1)
      const app = new Elysia().mount('/m', sub.fetch)
      export default app
      TS
  end

  it "bounds the routes that levels of mounts multiply" do
    routes = (0...300).map { |i| ".get('/r#{i}', () => 1)" }.join
    levels = (1..5).map { |level| "const a#{level} = new Elysia()#{(0...8).map { |i| ".mount('/#{i}', a#{level - 1}.fetch)" }.join}" }.join('\n')
    elapsed = Time.measure { paths("const a0 = new Elysia()#{routes}\n#{levels}\na5.listen(1)").size.should be >= 300 }
    elapsed.should be < 20.seconds
  end

  it "mounts what a factory returns" do
    paths(<<-TS).should eq(["/m/x/list"])
      const make = (prefix: string) => new Elysia({ prefix }).get('/list', () => 1)
      new Elysia().mount('/m', make('/x').fetch)
      TS
  end

  it "takes the first of the mounts on one path of a chain" do
    apps = "const a = new Elysia().get('/a', () => 1)\nconst b = new Elysia().get('/b', () => 1)\n"
    paths("#{apps}new Elysia().mount('/m', a.fetch).mount('/m/', b.fetch)").should eq(["/b", "/m/a"])
    paths("#{apps}new Elysia().mount('/m', () => new Response('ok')).mount('/m', a.fetch).mount('/n', b)").should eq(["/a", "/n/b"])
  end
end
