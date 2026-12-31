require "spec"
require "../../../src/miniparsers/elysia_extractor_ts"

private def paths(source : String) : Array(String)
  Noir::TreeSitterElysiaExtractor.extract_routes(source, path: "app.ts").map(&.path)
end

describe "Elysia plugin factories" do
  it "reports a factory's route under the prefix of every call" do
    paths(<<-TS).sort.should eq(["/v1/user/list", "/v2/user/list"])
      const make = (prefix: string) => new Elysia({ prefix }).get('/list', () => 'u')
      new Elysia().use(make('/v1/user')).use(make('/v2/user')).listen(3000)
      TS
  end

  it "keeps the line of the route's definition for each call" do
    routes = Noir::TreeSitterElysiaExtractor.extract_routes(<<-TS, path: "app.ts")
      const make = (prefix: string) =>
        new Elysia({ prefix })
          .get('/a', () => 1)
          .get('/b', () => 1)
      new Elysia().use(make('/x')).use(make('/y'))
      TS
    routes.map { |route| {route.path, route.line} }.should eq([{"/y/b", 3}, {"/x/b", 3}, {"/y/a", 2}, {"/x/a", 2}])
  end

  it "applies a prefix once when the returned instance is chained on" do
    paths(<<-TS).sort.should eq(["/api/own/extra", "/api/own/list"])
      const make = (prefix: string) => new Elysia({ prefix }).get('/list', () => 1)
      new Elysia({ prefix: '/api' }).use(make('/own').get('/extra', () => 1))
      TS
  end

  it "reads the innermost definition of a name" do
    paths(<<-TS).sort.should eq(["/inner/a", "/module/b"])
      const prefix = '/unrelated'
      const make = (prefix: string) => new Elysia({ prefix }).get('/b', () => 1)
      function wrap() {
        const make = (prefix: string) => new Elysia({ prefix }).get('/a', () => 1)
        return new Elysia().use(make('/inner'))
      }
      new Elysia().use(wrap()).use(make('/module'))
      TS
  end

  it "mounts on the instance a group callback is given, not on an outer `app`" do
    paths(<<-TS).sort.should eq(["/app/direct/a", "/app/group/nested/a"])
      const make = (prefix: string) => new Elysia({ prefix }).get('/a', () => 1)
      const app = new Elysia({ prefix: '/app' })
      app.group('/group', (app) => app.use(make('/nested')))
      app.use(make('/direct'))
      TS
  end

  it "leaves a route where it is written when no call can be told" do
    {
      "make(process.env.PREFIX)",
      "make(process.env.PREFIX ?? '/x')",
      "make(flag ? '/x' : '/y')",
      "make(...args)",
      "make(compute('/x'))",
      "unknown.make('/x')",
    }.each do |call|
      paths(<<-TS).should eq(["/list"])
        const make = (prefix: string) => new Elysia({ prefix }).get('/list', () => 1)
        new Elysia().use(#{call})
        TS
    end
  end

  it "doesn't use a value that may have changed" do
    paths(<<-TS).should eq(["/list"])
      let base = '/x'
      base = '/y'
      const make = (prefix: string) => new Elysia({ prefix }).get('/list', () => 1)
      new Elysia().use(make(base))
      TS
    paths(<<-TS).should eq(["/list"])
      const make = (prefix: string) => { prefix += '/z'; return new Elysia({ prefix }).get('/list', () => 1) }
      new Elysia().use(make('/x'))
      TS
  end

  it "doesn't choose between two definitions of one name" do
    paths(<<-TS).sort.should eq(["/a", "/b"])
      var make = (prefix: string) => new Elysia({ prefix }).get('/a', () => 1)
      var make = (prefix: string) => new Elysia({ prefix }).get('/b', () => 1)
      new Elysia().use(make('/x'))
      TS
  end

  it "keeps a route that is right without its caller when one caller can't be placed" do
    paths(<<-TS).sort.should eq(["/fixed/list", "/v1/fixed/list"])
      const make = () => new Elysia({ prefix: '/fixed' }).get('/list', () => 1)
      new Elysia({ prefix: '/v1' }).use(make())
      new Elysia({ prefix: process.env.PREFIX }).use(make())
      TS
  end

  it "stops at a factory that mounts itself" do
    paths(<<-TS).sort.should eq(["/a/b/two", "/a/one", "/self"])
      const one = (prefix: string) => new Elysia({ prefix }).get('/one', () => 1).use(two('/b'))
      const two = (prefix: string) => new Elysia({ prefix }).get('/two', () => 1).use(one('/c'))
      const self = self.get('/self', () => 1)
      new Elysia().use(one('/a'))
      TS
  end

  it "bounds the calls of factories that fan out" do
    source = String.build do |io|
      io << "const f0 = (p: string) => new Elysia({ prefix: p }).get('/leaf', () => 1)\n"
      1.upto(12) do |i|
        io << "const f#{i} = (p: string) => new Elysia({ prefix: p })"
        10.times { |j| io << ".use(f#{i - 1}('/#{j}'))" }
        io << '\n'
      end
      io << "new Elysia().use(f12('/root')).use(f0('/leafy'))\n"
    end
    paths(source).should contain("/leafy/leaf")
  end

  it "links a thousand calls without reading the factory again for each" do
    source = String.build do |io|
      io << "const make = (prefix: string) => new Elysia({ prefix })"
      50.times { |i| io << ".get('/r#{i}', () => 1)" }
      io << "\nconst app = new Elysia()\n"
      1000.times { |i| io << "app.use(make('/v#{i}'))\n" }
    end
    found = [] of String
    Time.measure { found = paths(source) }.should be < 10.seconds
    found.size.should eq(50_000)
    found.should contain("/v999/r49")
  end

  it "mounts what a factory returned where the variable that holds it is used" do
    {
      "new Elysia().group('/api', (app) => app.use(p))"                                                => ["/api/x/list"],
      "new Elysia({ prefix: '/o' }).use(p)"                                                            => ["/o/x/list"],
      "new Elysia().group('/api', (app) => app.use(p)).use(new Elysia({ prefix: '/o' }).use(p))"       => ["/api/x/list", "/o/x/list"],
      "const v1 = new Elysia({ prefix: '/v1' }).use(p)\nnew Elysia({ prefix: '/api' }).use(v1)"        => ["/api/v1/x/list"],
      "new Elysia({ prefix: '/api' }).use(p.get('/list', () => 1))"                                    => ["/api/x/list"],
      "p.listen(3000)"                                                                                 => ["/x/list"],
      "const plugins = [p, make('/y')]\nnew Elysia({ prefix: '/api' }).use(plugins)"                   => ["/list"],
      "const plugins = [p]\nplugins.forEach((q) => new Elysia({ prefix: '/api' }).use(q))"             => ["/list"],
      "class Plugins { static all() { return new Elysia().use(p) } }\nnew Elysia().use(Plugins.all())" => ["/list"],
    }.each do |mount, expected|
      paths(<<-TS).uniq.sort!.should eq(expected)
        const make = (prefix: string) => new Elysia({ prefix }).get('/list', () => 1)
        const p = make('/x')
        #{mount}
        TS
    end
  end

  it "keeps the written route of a factory that is also used in another way" do
    health = "const health = () => new Elysia().get('/health', () => 1)\n"
    {
      "new Elysia().use(health).group('/v1', (a) => a.use(health()))",
      "new Elysia().use(on && health()).group('/v1', (a) => a.use(health()))",
      "const app = new Elysia().group('/v1', (a) => a.use(health()));\n[health, health].forEach((p) => app.use(p()))",
      "const sub = health()\nconst app = new Elysia().group('/v1', (a) => a.use(health()));\n[sub].forEach((p) => app.use(p))",
    }.each { |mounts| paths(health + mounts).sort.should eq(["/health", "/v1/health"]) }
    paths(health + "new Elysia().group('/v1', (a) => a.use(health()))").should eq(["/v1/health"])
  end

  it "doesn't report a call whose result isn't mounted" do
    {
      "const disabled = make('/disabled')\nnew Elysia({ prefix: '/p' }).use(make('/x'))",
      "export const disabled = make('/disabled')\nexport default new Elysia({ prefix: '/p' }).use(make('/x'))",
      "new Elysia({ prefix: '/p' }).onError(() => { make('/never') }).use(make('/x'))",
    }.each do |mounts|
      paths(<<-TS).should eq(["/p/x/list"])
        const make = (prefix: string) => new Elysia({ prefix }).get('/list', () => 1)
        #{mounts}
        TS
    end
  end

  it "doesn't mount an argument at the prefix of the call it is given to" do
    {"make('/x')", "new Elysia().use(make('/x'))"}.each do |plugin|
      paths(<<-TS).should eq(["/list"])
        const make = (prefix: string) => new Elysia({ prefix }).get('/list', () => 1)
        const wrap = (plugin: any) => new Elysia({ prefix: '/w' }).use(plugin)
        export default new Elysia().use(wrap(#{plugin}))
        TS
    end
  end

  it "follows the factories that an app builder mounts" do
    {"", "export default createApp()", "createApp().listen(3000)", "const app = createApp()\napp.listen(3000)", "export const app = createApp()"}.each do |call|
      paths(<<-TS).sort.should eq(["/v1/list", "/v2/list"])
        const make = (prefix: string) => new Elysia({ prefix }).get('/list', () => 1)
        export const createApp = () => new Elysia().use(make('/v1')).use(make('/v2'))
        #{call}
        TS
    end
  end

  it "leaves out a prefix only for a plugin Elysia registers without it" do
    # `.use((app) => new Elysia())` drops the prefix around it, and an async
    # plugin in a group is lost.
    paths(<<-TS).sort.should eq(["/async", "/list", "/o/later/async"])
      const make = (prefix: string) => new Elysia({ prefix }).get('/list', () => 1)
      const later = async (prefix: string) => new Elysia({ prefix }).get('/async', () => 1)
      const never = async () => new Elysia().get('/async', () => 1)
      new Elysia({ prefix: '/o' }).use((app) => new Elysia({ prefix: '/z' }).use(make('/x'))).use(later('/later'))
      new Elysia().group('/g', (app) => app.use(never()))
      TS
  end

  it "reads a constant as the path of a route and of a group" do
    paths(<<-TS).sort.should eq(["/const", "/const/in", "/const/x/list"])
      const PATH = '/const'
      const make = (prefix: string) => new Elysia({ prefix }).get('/list', () => 1)
      new Elysia().get(PATH, () => 1).group(PATH, (app) => app.get('/in', () => 1).use(make('/x')))
      TS
  end

  it "mounts both plugins of a choice, not its condition" do
    paths(<<-TS).sort.should eq(["/t/a/one", "/t/b/two"])
      const a = () => new Elysia({ prefix: '/a' }).get('/one', () => 1)
      const b = (prefix: string) => new Elysia({ prefix }).get('/two', () => 1)
      new Elysia({ prefix: '/t' }).use(flags.get('/debug') ? a() : b('/b'))
      TS
  end

  it "keeps the written route when a plugin of that name comes from a module it can't find" do
    health = Noir::TreeSitterElysiaExtractor.scan("export const health = () => new Elysia().get('/health', () => 1)", path: "health.ts")
    v1 = Noir::TreeSitterElysiaExtractor.scan("import { health } from './health'\nnew Elysia({ prefix: '/v1' }).use(health())", path: "v1.ts")
    app = Noir::TreeSitterElysiaExtractor.scan("import { health } from '@org/health'\nnew Elysia().use(health())", path: "app.ts")
    found = Noir::TreeSitterElysiaExtractor::Linker.new([health, v1, app]) { |_, specifier| health if specifier == "./health" }
    found.routes.first.map(&.path).sort!.should eq(["/health", "/v1/health"])
  end

  it "follows `require`, and keeps the written route of a plugin loaded by `import()`" do
    {
      "const { health } = require('./health')\nnew Elysia().use(health())",
      "const { health } = await import('./health')\nnew Elysia().use(health())",
      "import('./health').then((loaded) => new Elysia().use(loaded.health()))",
      "export * as plugins from './health'",
    }.each do |source|
      health = Noir::TreeSitterElysiaExtractor.scan("export const health = () => new Elysia().get('/health', () => 1)", path: "health.ts")
      v1 = Noir::TreeSitterElysiaExtractor.scan("import { health } from './health'\nnew Elysia({ prefix: '/v1' }).use(health())", path: "v1.ts")
      app = Noir::TreeSitterElysiaExtractor.scan(source, path: "app.ts")
      found = Noir::TreeSitterElysiaExtractor::Linker.new([health, v1, app]) { |_, specifier| health if specifier == "./health" }
      found.routes.first.map(&.path).sort!.should eq(["/health", "/v1/health"])
    end
  end

  it "bounds a path that grows with every call" do
    # Each factory doubles what it is given.
    factories = (0...25).map { |i| "const f#{i} = (p: string) => new Elysia().use(f#{i + 1}(p + p))" }.join('\n')
    elapsed = Time.measure do
      paths("#{factories}\nconst f25 = (p: string) => new Elysia({ prefix: p }).get('/leaf', () => 1)\nnew Elysia().use(f0('/x'))").should eq(["/leaf"])
    end
    elapsed.should be < 5.seconds
  end

  it "bounds factories that all mount each other" do
    names = (0...20).to_a
    source = names.map { |i| "const f#{i} = () => new Elysia({ prefix: '/#{i}' }).get('/leaf', () => 1)#{names.reject(i).map { |j| ".use(f#{j}())" }.join}" }.join('\n')
    elapsed = Time.measure { paths("#{source}\nnew Elysia().use(f0())").should_not be_empty }
    elapsed.should be < 20.seconds
  end
end
