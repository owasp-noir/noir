require "../../spec_helper"
require "file_utils"
require "../../../src/miniparsers/nest_route_table"

private MODULES = "import { A, B } from './modules';\n"
private TABLE   = MODULES + "export const routes = [{ path: 'x', module: A }];\n"
private IMPORT  = "import { routes } from './routes';\n"

# "path module" of each mount `register(...)` in app.ts stands for, nil when
# its table is not read.
private def mounts(app : String, routes : String = TABLE, others = {} of String => String) : Array(String)?
  dir = File.realpath(Dir.tempdir) + "/noir-nest-table-#{Random::Secure.hex(6)}"
  Dir.mkdir_p(dir)
  files = {"app.ts" => app, "routes.ts" => routes, "modules.ts" => "export class A {}\nexport class B {}\n"}.merge(others)
  files.each { |name, text| File.write(File.join(dir, name), text) }
  CodeLocator.instance.scan_base_paths = [dir]
  Noir::JSHandlerResolver.reset
  declares = ->(path : String, name : String) { path.ends_with?("/modules.ts") && name.in?("A", "B") }
  table = Noir::NestRouteTable.new(files.keys.map { |name| File.join(dir, name) }, ->(path : String) { File.read(path) }, declares)
  open = app.byte_index("register(").as(Int32) + 8
  found = table.mounts(File.join(dir, "app.ts"), open)
  table.doubtful?("A").should eq(found.nil? && !others.empty?) if others.has_key?("doubt.ts")
  found.try &.map { |mount| "#{mount.path || "?"} #{mount.name}" }
ensure
  CodeLocator.instance.scan_base_paths = [] of String
  FileUtils.rm_rf(dir) if dir
end

describe Noir::NestRouteTable do
  it "flattens children and lets the last mount of a module win" do
    mounts(MODULES + "register([{ path: 'x', module: A, children: [B] }])").should eq(["/x A", "/x B"])
    mounts(MODULES + "register([{ path: '/x/', children: [{ path: 'y', module: A }] }, { path: 'z', module: A }])").should eq(["/z A"])
  end

  it "follows a name through imports, barrels, default exports and aliases" do
    mounts(IMPORT + "register(routes)").should eq(["/x A"])
    mounts("import { r } from './b';\nregister(r)", others: {"b.ts" => "export { routes as r } from './routes';"}).should eq(["/x A"])
    mounts("import { routes } from './b';\nregister([...routes])", others: {"b.ts" => "export * from './routes';"}).should eq(["/x A"])
    mounts("import * as all from './routes';\nregister(all.routes)").should eq(["/x A"])
    mounts("import r from './routes';\nregister(r)", MODULES + "const t = [{ path: 'x', module: A }]\n\nexport default t").should eq(["/x A"])
    mounts("import r from './routes';\nregister(r)", MODULES + "export default [{ path: 'x', module: A }];").should eq(["/x A"])
  end

  it "reads names in the file that writes them" do
    routes = MODULES + "const P = 'own';\nconst kid = { path: P, module: B };\nexport const routes = [{ path: 'x', children: [kid] }];"
    mounts(IMPORT + "const P = 'other';\nregister(routes)", routes).should eq(["/x/own B"])
    mounts(IMPORT + "function f() { const routes = [] }\nregister(routes)").should eq(["/x A"])
  end

  it "leaves a path that is not a literal open" do
    mounts(IMPORT + "register(routes)", MODULES + "export const routes = [{ path: env.P, module: A }];").should eq(["? A"])
  end

  it "does not read a table that is computed or not fully literal" do
    ["build()", "[{ path: 'x', module: A }].map(f)", "[{ path: 'x', module: A, [k]: 'y' }]", "[{ path: 'x', module: A, ...o }]",
     "[{ path: 'x', module: A }, ...more()]", "[{ path: '', module: A }]", "[{ module: A }]"].each do |table|
      mounts(IMPORT + "register(routes)", MODULES + "export const routes = #{table};").should be_nil
    end
    mounts(IMPORT + "register(routes)", TABLE.sub("const", "let")).should be_nil
  end

  it "does not read a table anything else may write to" do
    ["routes.reverse();", "routes[0].path = 'y';", "patch(routes);", "const all = [...routes];", "`${routes.pop()}`;"].each do |use|
      mounts(IMPORT + "register(routes)", TABLE + use).should be_nil
      mounts(IMPORT + "register(routes)", others: {"doubt.ts" => IMPORT + use}).should be_nil
    end
    mounts(IMPORT + "register(routes)", others: {"s.ts" => "import * as all from './routes';\nconst { routes } = all;"}).should be_nil
    mounts(IMPORT + "register(routes)", others: {"s.ts" => "import('./routes').then(f);"}).should be_nil
    mounts(IMPORT + "const f = (routes) => register(routes)").should be_nil
    mounts(IMPORT + "register(routes)", others: {"doubt.ts" => "import type { routes } from './routes';\nconst o = { routes: 1 };"}).should eq(["/x A"])
  end

  it "does not read an entry used twice, or a name two modules export" do
    mounts(MODULES + "const kids = [{ path: 'k', module: A }];\nregister([{ path: 'x', children: kids }, { path: 'y', children: kids }])").should be_nil
    mounts("import { routes } from './b';\nregister(routes)", others: {"b.ts" => "export * from './routes';\nexport * from './c';", "c.ts" => TABLE}).should be_nil
  end
end
