require "../../spec_helper"
require "../../../src/analyzer/analyzers/javascript/nuxtjs"

private NUXT4 = %({"dependencies":{"nuxt":"^4.0.0"}})
private PAGE  = "<template><p>page</p></template>"

# Scans virtual files; a config is given by its options.
private def nuxt_urls(files : Hash(String, String)) : Array(String)
  root = File.expand_path("virtual-nuxt")
  CodeLocator.instance.clear_all
  files.each do |path, source|
    source = "export default defineNuxtConfig({ #{source} })" if path.ends_with?("nuxt.config.ts")
    CodeLocator.instance.register_file(File.join(root, path), source)
  end
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(root)])
  Analyzer::Javascript::Nuxtjs.new(options).analyze.map(&.url).sort!
ensure
  CodeLocator.instance.clear_all
end

private def configured(config : String, extra = {} of String => String) : Array(String)
  nuxt_urls({"package.json" => NUXT4, "nuxt.config.ts" => config, "app/pages/about.vue" => PAGE, "server/api/ping.get.ts" => "export default 1"}.merge(extra))
end

describe "Nuxt page routes" do
  it "keeps server routes and drops the page table of an open config" do
    configured("").should eq(["/about", "/api/ping"])
    ["srcDir: dir()", "dir: { pages: name }", "pages: flag", "pages: { enabled: false }", "pages: { pattern: ['x'] }", "...shared", "ignore: [glob()]", "ignorePrefix: '_'",
     "hooks: { 'pages:extend' (pages) { pages.splice(0, 1) } }"].each { |config| configured(config).should eq(["/api/ping"]) }
  end

  it "leaves the prefix out when the base is not a literal" do
    configured("app: { baseURL: process.env.BASE || '/x/' }").should eq(["/about", "/api/ping"])
    configured("app: { baseURL: '/x' }").should eq(["/x/about", "/x/api/ping"])
  end

  it "honours ignore patterns and custom router options" do
    configured("ignore: ['app/pages/about.vue']").should eq(["/api/ping"])
    configured("", {".nuxtignore" => "# drafts\nabout.*\n"}).should eq(["/api/ping"])
    configured("", {"app/router.options.ts" => "export default { routes: (all) => all.slice(1) }"}).should eq(["/api/ping"])
    configured("", {"app/router.options.ts" => "// routes\nexport default { linkActiveClass: 'on' }"}).should eq(["/about", "/api/ping"])
  end

  it "reports only the unprefixed locale of an i18n app" do
    i18n = "modules: ['@nuxtjs/i18n'], i18n: "
    configured("#{i18n}{ defaultLocale: 'en' }", {"app/pages/team.vue" => "<script setup>\ndefineI18nRoute({ paths: { en: '/crew' } })\n</script>"}).should eq(["/about", "/api/ping"])
    ["{ strategy: 'prefix', defaultLocale: 'en' }", "{}", "options", "{ defaultLocale: 'en', customRoutes: 'config' }"].each { |options| configured(i18n + options).should eq(["/api/ping"]) }
  end

  it "takes merged options and module paths from layers" do
    layer = {"base/nuxt.config.ts" => "app: { baseURL: '/l' }, dir: { pages: 'views' }, modules: ['./add']", "app/views/two.vue" => PAGE, "base/app/views/three.vue" => PAGE,
             "add.ts" => "import { extendPages } from '@nuxt/kit'\nexport default () => extendPages(p => p.push({ path: '/root', file: 'x' }))",
             "base/add.ts" => "import { extendPages } from '@nuxt/kit'\nexport default () => extendPages(p => p.push({ path: '/layer', file: 'x' }))"}
    configured("extends: './base'", layer).should eq(["/l/api/ping", "/l/root", "/l/three", "/l/two"])
  end

  it "leaves out pages that share a route name, and those below them" do
    page = ->(names : Array(String)) { names.to_h { |name| {"app/pages/#{name}.vue", PAGE} } }
    configured("", page.call(["user-settings", "user/settings", "user/other"])).should eq(["/about", "/api/ping", "/user/other"])
    configured("", page.call(["team-list", "team/list", "team/list/new", "team/index"])).should eq(["/about", "/api/ping", "/team"])
    configured("", page.call(["blog-id", "blog/[id]"])).should eq(["/about", "/api/ping"])
    # A parent that its index page answers for has no name.
    configured("", page.call(["team", "team/index", "team/ann"])).should eq(["/about", "/api/ping", "/team", "/team/ann"])
    configured("", {"app/pages/user-settings.vue" => PAGE, "app/pages/user/settings.vue" => "<script setup>\ndefinePageMeta({ name: 'mine' })\n</script>"}).should eq(["/about", "/api/ping", "/user-settings", "/user/settings"])
    configured("", {"app/pages/x.vue" => "<script setup>\ndefinePageMeta({ name: 'about' })\n</script>"}).should eq(["/api/ping"])
  end

  it "keeps the last page added under a route name" do
    add = ->(body : String) { "import { extendPages } from '@nuxt/kit'\nexport default () => extendPages((pages) => { #{body} })" }
    both = "pages.push({ name: 'promo', path: '/one', file: './x' }); pages.push({ name: 'promo', path: '/two', alias: '/2', file: './x' })"
    configured("", {"modules/a.ts" => add.call("pages.push({ name: 'about', path: '/about-us', file: './x' }); #{both}")}).should eq(["/2", "/about-us", "/api/ping", "/two"])
    configured("", {"modules/a.ts" => add.call("pages.unshift({ name: 'about', path: '/about-us', file: './x' })")}).should eq(["/about", "/api/ping"])
    configured("", {"modules/a.ts" => add.call(both), "modules/b.ts" => add.call("pages.push({ name: 'promo', path: '/three', file: './x' })")}).should eq(["/about", "/api/ping"])
  end

  it "looks for i18n in its options when the modules are not all readable" do
    i18n = "i18n: { strategy: 'prefix', defaultLocale: 'en' }"
    ["modules: ['@nuxtjs/i18n', process.env.A && 'x'].filter(Boolean), #{i18n}", "modules: ['@pinia/nuxt', ...extra], #{i18n}", "modules: ['nuxt-i18n-micro']"].each { |config| configured(config).should eq(["/api/ping"]) }
  end

  it "keeps a server package below the app out of its base" do
    configured("app: { baseURL: '/shop/' }", {"services/bff/package.json" => %({"dependencies":{"h3":"^1"}}), "services/bff/server/api/s.ts" => "", "server/package.json" => "{}"}).should eq(["/api/s", "/shop/about", "/shop/api/ping"])
  end

  it "reads the options of a production build" do
    configured("app: { baseURL: '/x/' }, $production: { app: { baseURL: '/prod/' } }").should eq(["/prod/about", "/prod/api/ping"])
    configured("app: { baseURL: '/x/' }, $env: { production: { app: { baseURL: '/e/' } }, staging: { app: { baseURL: '/s/' } } }").should eq(["/e/about", "/e/api/ping"])
    configured("app: { baseURL: '/x/' }, $development: { app: { baseURL: '/dev/' } }").should eq(["/x/about", "/x/api/ping"])
    ["$production: options", "$production: { pages: false }", "$production: { ignore: ['app/pages/about.vue'] }",
     "$production: { hooks: { 'pages:extend' (pages) { pages.splice(0, 1) } } }"].each { |config| configured(config).should eq(["/api/ping"]) }
  end

  it "serves an extended app under its own base too" do
    nuxt_urls({"web/package.json" => NUXT4, "web/nuxt.config.ts" => "", "web/app/pages/a.vue" => PAGE, "web/server/api/w.get.ts" => "",
               "admin/package.json" => NUXT4, "admin/nuxt.config.ts" => "extends: ['../web'], app: { baseURL: '/admin' }"}).should eq(["/a", "/admin/a", "/admin/api/w", "/api/w"])
  end

  it "gives a shared layer the base of each app, whatever the order" do
    shared = {"base/nuxt.config.ts" => "", "base/app/pages/p.vue" => PAGE, "base/server/api/s.get.ts" => ""}
    apps = {"a", "b"}.each_with_object(shared) do |name, files|
      files["#{name}/package.json"] = NUXT4
      files["#{name}/nuxt.config.ts"] = "extends: ['../base'], app: { baseURL: '/#{name}/' }"
    end
    nuxt_urls(apps).should eq(["/a/api/s", "/a/p", "/b/api/s", "/b/p"])
    # The based app comes first here, and `web` stays an app of its own.
    nuxt_urls({"admin/package.json" => NUXT4, "admin/nuxt.config.ts" => "extends: ['../web'], app: { baseURL: '/admin' }",
               "web/package.json" => NUXT4, "web/nuxt.config.ts" => "", "web/server/api/w.get.ts" => ""}).should eq(["/admin/api/w", "/api/w"])
  end

  it "serves proxy rules with and without the base, and Nuxt 2 forwards as written" do
    rules = "routeRules: { '/p/**': { proxy: 'https://x.test/**' }, '/old': { redirect: '/new' } }"
    configured("#{rules}, app: { baseURL: '/x/' }").should eq(["/p/**", "/x/about", "/x/api/ping", "/x/p/**"])
    configured(rules).should eq(["/about", "/api/ping", "/p/**"])
    configured("modules: ['@nuxtjs/proxy'], proxy: [['/q', {}]], serverMiddleware: [{ path: '/hook', handler: 'h' }], app: { baseURL: '/x' }").should eq(["/hook", "/q/**", "/x/about", "/x/api/ping"])
  end

  it "needs a project that installs Nuxt" do
    nuxt_urls({"package.json" => %({"peerDependencies":{"nuxt":"^4"}}), "app/pages/a.vue" => PAGE}).should be_empty
    # A module's manifest above its playground is no app; test projects are not served.
    nuxt_urls({"package.json" => NUXT4, "pages/a.vue" => PAGE, "playground/nuxt.config.ts" => "", "playground/pages/b.vue" => PAGE,
               "test/fixtures/x/nuxt.config.ts" => "", "test/fixtures/x/pages/c.vue" => PAGE}).should eq(["/b"])
  end

  it "keeps every other route beside a page file named by groups only" do
    group = {"app/pages/(marketing).vue" => PAGE, "app/pages/(marketing)/x.vue" => PAGE, "app/pages/(a)/(b).vue" => PAGE}
    configured("", group).should eq(["/about", "/api/ping", "/x"])
    nuxt_urls({"one/package.json" => NUXT4, "one/app/pages/(a).vue" => PAGE, "two/package.json" => NUXT4, "two/app/pages/b.vue" => PAGE, "two/server/api/t.get.ts" => ""}).should eq(["/api/t", "/b"])
  end

  it "takes the Nuxt 4 layout from future.compatibilityVersion" do
    files = {"package.json" => %({"dependencies":{"nuxt":"^3.12.0"}}), "app/pages/a.vue" => PAGE, "pages/b.vue" => PAGE}
    nuxt_urls(files.merge({"nuxt.config.ts" => "future: { compatibilityVersion: 4 }"})).should eq(["/a"])
    nuxt_urls(files.merge({"nuxt.config.ts" => ""})).should eq(["/b"])
  end

  it "reports no page of a Nuxt 2 app, nor of one that may be" do
    files = {"pages/about.vue" => PAGE, "pages/_id.vue" => PAGE, "server/api/ping.get.ts" => ""}
    based = files.merge({"nuxt.config.js" => "module.exports = { router: { base: '/app/' } }"})
    two = {"package.json" => %({"dependencies":{"nuxt":"^2.15.0"}})}
    [based, files.merge(two), based.merge(two), based.merge({"package.json" => %({"dependencies":{"nuxt-edge":"latest"}})}),
     based.merge({"package.json" => %({"dependencies":{"nuxt":"latest"}})}), files.merge({"nuxt.config.js" => "module.exports = { modules: ['./add'] } // defineNuxtConfig()"}),
     files.merge({"nuxt.config.ts" => "router: { base: '/app/' }"})].each { |app| nuxt_urls(app).should eq(["/api/ping"]) }
    # A config only Nuxt 3 and later take, or no config at all, leaves no such doubt.
    nuxt_urls(files.merge({"nuxt.config.ts" => ""})).should eq(["/about", "/api/ping"])
    nuxt_urls(files.merge({"package.json" => %({"dependencies":{"nuxt":"latest"}})})).should eq(["/about", "/api/ping"])
    # The option means nothing to Nuxt 3, which takes `app.baseURL`.
    nuxt_urls(files.merge({"nuxt.config.ts" => "router: { options: {} }", "package.json" => NUXT4})).should eq(["/_id", "/about", "/api/ping"])
  end

  it "reads modules/ beside srcDir before Nuxt 4" do
    add = ->(path : String) { "import { extendPages } from '@nuxt/kit'\nexport default () => extendPages(p => p.push({ path: '#{path}', file: 'x' }))" }
    files = {"nuxt.config.ts" => "srcDir: 'src'", "modules/a.ts" => add.call("/root"), "src/modules/b.ts" => add.call("/src")}
    nuxt_urls(files.merge({"package.json" => %({"dependencies":{"nuxt":"3.21.0"}})})).should eq(["/src"])
    nuxt_urls(files.merge({"package.json" => NUXT4})).should eq(["/root"])
    nuxt_urls(files.merge({"package.json" => %({"dependencies":{"nuxt":"latest"}})})).should be_empty
  end
end
