require "../../spec_helper"
require "../../../src/miniparsers/nuxt_pages"

private def urls(*files : String) : Array(String)
  Noir::NuxtPages.table(files.to_h { |file| {file, Noir::NuxtPages::Meta.new} }).values.flatten.uniq!.sort!
end

private def pushed(body : String, before : String = "") : {Array(String), Bool}
  source = "import { extendPages } from '@nuxt/kit'\nconst f = './f.vue'\n#{before}\nexport default () => { extendPages((pages) => { #{body} }) }"
  found = Noir::NuxtPages.mutations(source, "m.ts") { Noir::NuxtPages::Meta.new }
  {found.pushes.flat_map(&.paths), found.certain}
end

describe Noir::NuxtPages do
  it "reads the page file grammar" do
    urls("[a]/[b-c].vue").should eq(["/:a/:bc"])
    urls("v[major]x.vue", "[from]-to.vue").should eq(["/v{major}x", "/{from}-to"])
    urls("foo-[[bar]].vue").should eq(["/foo-", "/foo-:bar"])
    # The one value of `/opt/1` goes to the first parameter.
    urls("opt/[[a]]/[[b]].vue").should eq(["/opt", "/opt/:a", "/opt/:a/:b"])
    urls("club/index/hall.vue", "index.vue", "index/nested.vue").should eq(["/", "/club/hall", "/nested"])
    urls("-dir/page.vue").should eq(["/-dir/page"])
  end

  it "leaves out files Nuxt ignores or rejects" do
    urls("-draft.vue", ".hidden/x.vue", "a.test.ts", "b.stories.ts", "c.d.ts", "d.css", "[].vue", "[...].vue", "[open.vue", "().vue", "[a.b].vue", "[index].vue", "index/alone.vue").should be_empty
  end

  it "gives a file named by groups only no URL, and keeps the pages around it" do
    urls("(marketing).vue").should be_empty
    urls("(a)/(b).vue", "(a)(b).client.vue", "team/(c).vue").should be_empty
    urls("(marketing).vue", "(marketing)/x.vue", "(a)/(b).vue", "(a)/index.vue", "team/(c).vue", "team/ann.vue", "about.vue").should eq(["/", "/about", "/team/ann", "/x"])
    moved = Noir::NuxtPages::Meta.new("/moved")
    Noir::NuxtPages.table({"(a).vue" => moved, "team/(c).vue" => moved, "team/ann.vue" => Noir::NuxtPages::Meta.new}).should be_empty
  end

  it "caps the variants of optional segments" do
    urls((1..8).map { |i| "s#{i}/[[p#{i}]]" }.join('/') + ".vue").size.should eq(Noir::NuxtPages::MAX_URL_VARIANTS)
  end

  it "moves child pages with their parent" do
    meta = Noir::NuxtPages::Meta
    table = Noir::NuxtPages.table({"hub.vue" => meta.new("/center", ["/mid"]), "hub/desk.vue" => meta.new, "lost.vue" => meta.new(certain: false), "lost/child.vue" => meta.new})
    table.should eq({"hub.vue" => ["/center", "/mid"], "hub/desk.vue" => ["/center/desk", "/mid/desk"]})
  end

  it "reads vue-router paths" do
    Noir::NuxtPages.router_urls("/rx/:n(\\d+(?:-\\d)?)/:tail(.*)*").should eq(["/rx/:n/:tail"])
    Noir::NuxtPages.router_urls("/:lang?/deals").should eq(["/deals", "/:lang/deals"])
    ["relative", "*", "/a\\:b", "/:x(", "/a?b"].each { |path| Noir::NuxtPages.router_urls(path).should be_nil }
  end

  it "reads definePageMeta from component scripts only" do
    vue = ->(script : String) { Noir::NuxtPages.page_meta("<!-- <script>definePageMeta({ path: '/no' })</script> -->\n<script setup lang=\"ts\" generic=\"T extends Array<string>\">\n#{script}\n</script>\n<template>definePageMeta({ path: '/no' })</template>", "p.vue") }
    vue.call("definePageMeta({ path: `/a`, alias: '/b' })").should eq(Noir::NuxtPages::Meta.new("/a", ["/b"]))
    vue.call("// definePageMeta({ path: '/no' })").should eq(Noir::NuxtPages::Meta.new)
    ["path: where()", "path: 'relative'", "...shared"].each { |entry| vue.call("definePageMeta({ #{entry} })").certain.should be_false }
  end

  it "reads the config literals it is sure of" do
    config = Noir::NuxtPages.config("const dir = 'views'\nexport default defineNuxtConfig({ srcDir: from(), dir: { pages: dir }, pages: { pattern: ['*'] }, extends: [['./a', {}], theme], modules: ['./m', () => {}] })", "nuxt.config.ts")
    config["srcDir"].should eq(:unknown)
    config["dir.pages"].should eq("views")
    config["pages"].should eq(:object)
    config["app.baseURL"].should be_nil
    {config.list("extends"), config.list("modules"), config.unknown?}.should eq({["./a"], ["./m"], false})
    Noir::NuxtPages.config("module.exports = { srcDir: 'client', ...shared }", "nuxt.config.js")["srcDir"].should eq(:unknown)
    Noir::NuxtPages.config("export default merge(a, b)", "nuxt.config.ts").unknown?.should be_true
  end

  it "takes pushes to the callback's own page array" do
    pushed("pages.push({ path: P + '/x', file: f }, { path: `${P}/y`, file: f })", "const P = '/p'").should eq({["/p/x", "/p/y"], true})
    pushed("pages.push({ path: '/box', children: [{ path: 'in', file: f }, { path: '/abs', file: f }] })").should eq({["/box/in", "/abs"], true})
    pushed("list.push({ path: '/list', file: f }); ((pages) => pages.push({ path: '/inner', file: f }))([])").should eq({[] of String, true})
    pushed("pages.push({ path: P, file: f }, { path: `/r/${code}`, file: f }, { path: 'rel', file: f }, page)", "let P = '/p'").should eq({[] of String, true})
    ["const { extendPages } = require('@nuxt/kit')\nextendPages", "import * as kit from '@nuxt/kit'\nkit.extendPages"].each do |call|
      found = Noir::NuxtPages.mutations("#{call}((pages) => { pages.push({ path: '/x', file: f }) })", "m.ts") { Noir::NuxtPages::Meta.new }
      {found.pushes.size, found.certain}.should eq({0, false})
    end
  end

  it "is not certain once a callback may move or drop pages" do
    ["pages.splice(0, 1)", "rewrite(pages)", "pages.length = 0", "for (const page of pages) { page.path = '/x' + page.path }",
     "for (const p of pages) { p.path += '-x' }", "for (const p of pages) { p['path'] = '/v2' + p.path }", "for (const p of pages) { p[key] = 1 }",
     "pages.forEach((page) => rewrite(page))", "const home = pages.find(p => p.name); home.children.pop()"].each { |body| pushed(body)[1].should be_false }
    ["pages.forEach((page) => { page.meta = { auth: true } })", "if (pages.some(p => p.path === '/a')) return", "const n = pages.length"].each { |body| pushed(body)[1].should be_true }
    ["'pages:extend': extend", "'pages:resolved' (pages) {}", "...shared"].each do |entry|
      Noir::NuxtPages.mutations("// pages:extend\nexport default defineNuxtConfig({ hooks: { #{entry} } })", "nuxt.config.ts") { Noir::NuxtPages::Meta.new }.certain.should be_false
    end
  end

  it "applies the path of a pushed component" do
    source = "import { extendPages } from '@nuxt/kit'\nextendPages((pages) => { pages.push({ path: '/a', alias: '/b', file: resolve('./x.vue') }) })"
    seen = [] of String
    found = Noir::NuxtPages.mutations(source, "m.ts") { |file| seen << file; Noir::NuxtPages::Meta.new("/moved") }
    {seen, found.pushes.flat_map(&.paths)}.should eq({["./x.vue"], ["/moved", "/b"]})
  end

  it "follows names to the component of a pushed page" do
    setup = "const file = resolve('../r/a.vue')\nconst view = file\nconst dir = resolve('./r')\nlet open = './l.vue'\nconst loop = resolve(loop)"
    files = {"file" => "../r/a.vue", "file: view" => "../r/a.vue", "file: resolve(dir, 'b.vue')" => "./r/b.vue", "file: await find('./c')" => "./c",
             "file: join(root(), './d.vue')" => "~/./d.vue", "file: fileURLToPath(new URL('./e.vue', import.meta.url))" => "./e.vue",
             "file: open" => nil, "file: loop" => nil, "file: pick()" => nil, "file: on ? './a.vue' : './b.vue'" => nil, "file: resolve('./r', name)" => nil}
    files.each do |entry, expected|
      seen = [] of String
      source = "import { extendPages } from '@nuxt/kit'\n#{setup}\nextendPages((pages) => { pages.push({ path: '/a', #{entry} }) })"
      found = Noir::NuxtPages.mutations(source, "m.ts") { |file| seen << file; Noir::NuxtPages::Meta.new }
      # A component that is not known may give itself another path.
      {entry, seen, found.pushes.size}.should eq({entry, [expected].compact, expected ? 1 : 0})
    end
  end

  it "takes only the registrations and pushes that run" do
    add = "extendPages((pages) => { pages.push({ path: '/x', file: './f.vue' }) })"
    drop = "extendPages((pages) => { pages.pop() })"
    runs = ->(source : String) do
      found = Noir::NuxtPages.mutations("import { extendPages } from '@nuxt/kit'\n#{source}", "m.ts") { Noir::NuxtPages::Meta.new }
      {source, found.pushes.size, found.certain}
    end
    ["export default defineNuxtModule({ setup() { #{add} } })", "export default async function (o, nuxt) { if (o.on) #{add} }", "module.exports = () => { #{add} }",
     "function go() { #{add} }\nexport default defineNuxtModule({ setup() { go() } })", "const setup = () => #{add}\nconst mod = defineNuxtModule({ setup })\nexport default mod",
     "export default (o, nuxt) => { nuxt.hook('ready', () => #{add}) }", "function go() { #{add} }\nexport { go as default }", "export default () => { if (false) {} else { #{add} } }",
     "export default defineNuxtConfig({ modules: [(o, nuxt) => { #{add} }] })", "(() => { #{add} })()",
     "const table = { go() { #{add} } }\nexport default () => table.go()", "const go = () => #{add}\nconst table = { go }\nexport default () => table.go()",
     "export default defineNuxtConfig({ hooks: { 'modules:done'() { #{add} } } })", "const config = { hooks: { ready() { #{add} } } }\nexport default config"].each { |source| runs.call(source).should eq({source, 1, true}) }
    ["function never() { #{add}; #{drop} }", "const off = false\nif (off) { #{add}; #{drop} }", "export default () => { return; #{add} }", "function a() { b() }\nfunction b() { a(); #{add} }",
     "const table = { go() { #{add} }, other() {} }\nexport default () => table.other()", "false && #{add}", "true ? 0 : #{add}", "const mod = defineNuxtModule({ setup() { #{add} } })\nexport default other"].each { |source| runs.call(source).should eq({source, 0, true}) }
    ["nuxt.options.dev", "import.meta.dev", "process.env.NODE_ENV !== 'production'"].each do |dev|
      ["if (#{dev}) { #{add} }", "if (!(#{dev})) return\n#{add}", "if (!(#{dev})) { return }\n#{add}"].each do |body|
        source = "export default (o, nuxt) => { #{body} }"
        runs.call(source).should eq({source, 0, true})
      end
    end
    runs.call("export default (o, nuxt) => { if (nuxt.options.dev) return\n#{add} }")[1].should eq(1)
    # Another file may call these: nothing is added, and a drop still counts.
    ["export function go() { #{add} }", "function go() { #{add} }\nexport { go }", "export default () => () => #{add}", "class Pages { go() { #{add} } }"].each { |source| runs.call(source).should eq({source, 0, true}) }
    runs.call("export const go = () => #{drop}")[2].should be_false

    pushed("if (false) { pages.push({ path: '/dead', file: f }); pages.splice(0, 1) }; const add = (path) => pages.push({ path: '/used', file: f }); add()").should eq({["/used"], true})
    pushed("const never = () => pages.push({ path: '/never', file: f })").should eq({[] of String, true})
  end
end
