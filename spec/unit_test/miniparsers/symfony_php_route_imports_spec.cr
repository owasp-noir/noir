require "spec"
require "../../../src/miniparsers/symfony_route_imports"

private CONFIG = "<?php\nnamespace Symfony\\Component\\Routing\\Loader\\Configurator;\n"

private def symfony_app(sources : Hash(String, String))
  sources = sources.transform_keys { |path| File.join("/app", path) }
  imports = Noir::SymfonyRouteImports.new
  imports.collect(sources.keys) { |path| sources[path] }
  imports
end

private def prefixes(imports, path : String) : Array(String)
  imports.controller_mounts_for("/app/#{path}").map(&.chain.join(&.prefix))
end

private def closure(body : String)
  "#{CONFIG}return function (RoutingConfigurator $r) { #{body} };"
end

private def kernel(body : String)
  "#{CONFIG}class Kernel { use MicroKernelTrait { configureRoutes as own; }\nfunction configureRoutes(RoutingConfigurator $r) { #{body} } }"
end

# The routes of a routing file that nothing certainly replaces, as mounted.
private def served(imports, path : String) : Array(String)
  file = "/app/#{path}"
  found = [] of String
  return found unless imports.routing_file?(file)
  imports.declarations(file) { raise "not collected" }.each_with_index do |route, index|
    next unless route.is_a?(Noir::SymfonyRouteImports::Route) && route.certain
    imports.mounts_for(file).each do |mount|
      route.paths.each do |locale, own_path|
        next unless mount.serves?(locale)
        next if imports.config_claim(file, mount, route, locale, index).try { |own| imports.replaced?(own) }
        found << mount.chain.join(&.prefix) + own_path
      end
    end
  end
  found
end

private def paths(imports, path : String)
  imports.declarations("/app/#{path}") { raise "not collected" }.compact_map { |entry| entry.paths.map(&.[1]) if entry.is_a?(Noir::SymfonyRouteImports::Route) }.flatten
end

describe Noir::SymfonyRouteImports do
  it "follows imports between PHP and YAML files in both directions" do
    imports = symfony_app({
      "config/routes.php"      => "#{CONFIG}return Routes::config(['a' => ['resource' => 'parts/a.yaml', 'prefix' => '/a']]);",
      "config/parts/a.yaml"    => "b: {resource: b.php, prefix: /b}",
      "config/parts/b.php"     => "#{CONFIG}return fn (RoutingConfigurator $r) => $r->import('../../src/', 'attribute')->prefix('/c');",
      "config/parts/stray.php" => "#{CONFIG}return Routes::config(['s' => ['resource' => '../../src/', 'prefix' => '/stray', 'name_prefix' => 's_']]);",
    })
    prefixes(imports, "src/Page.php").should eq(["/a/b/c"])
    imports.routing_file?("/app/config/parts/b.php").should be_true
    imports.routing_file?("/app/config/parts/stray.php").should be_false
  end

  it "leaves a malformed imported file for the analyzer to report" do
    imports = symfony_app({"config/routes.yaml" => "a: {resource: parts/a.yaml}", "config/parts/a.yaml" => "a: [\n"})
    imports.routing_file?("/app/config/parts/a.yaml").should be_true
    expect_raises(YAML::ParseException) { imports.declarations("/app/config/parts/a.yaml") { "a: [\n" } }
  end

  it "loads config/routes.php by itself only without a config/routes.yaml" do
    php = "#{CONFIG}return Routes::config(['a' => ['path' => '/a']]);"
    symfony_app({"config/routes.php" => php}).routing_file?("/app/config/routes.php").should be_true
    symfony_app({"config/routes.php" => php, "config/routes.yaml" => ""}).routing_file?("/app/config/routes.php").should be_false
    imported = symfony_app({"config/routes.php" => php, "config/routes.yaml" => "p: {resource: routes.php, prefix: /p}"})
    imported.mounts_for("/app/config/routes.php").map(&.chain.first.prefix).should eq(["/p"])
  end

  it "does not mount a bundle's or a globbed file at its bare path" do
    php = "#{CONFIG}return Routes::config(['a' => ['path' => '/a']]);"
    imports = symfony_app({
      "config/routes.yaml"             => "b: {resource: '@Acme/config/routes.php', prefix: /acme}\ng: {resource: 'routes/x/*.php', prefix: /x}",
      "config/routes/x/one.php"        => php,
      "bundles/acme/config/routes.php" => php,
    })
    imports.routing_file?("/app/bundles/acme/config/routes.php").should be_false
    imports.routing_file?("/app/config/routes/x/one.php").should be_false
  end

  it "keeps a class that is a controller and a Kernel in separate lookups" do
    imports = symfony_app({
      "config/routes.yaml" => "k: {resource: ../src/Kernel.php, type: attribute, prefix: /site}",
      "src/Kernel.php"     => "#{CONFIG}class Kernel { function configureRoutes(RoutingConfigurator $r) { $r->import('../config/routes.yaml')->prefix('/v1')->namePrefix('v1_'); } }",
    })
    prefixes(imports, "src/Kernel.php").should eq(["/v1/site"])
    imports.mounts_for("/app/src/Kernel.php").map(&.chain.size).should eq([0])
  end

  it "drops an excluded controller unless another import could load it" do
    skipping = "a: {resource: ../src/, prefix: /a, exclude: ../src/Skip.php}\n"
    prefixes(symfony_app({"config/routes.yaml" => skipping}), "src/Page.php").should eq(["/a"])
    prefixes(symfony_app({"config/routes.yaml" => skipping}), "src/Skip.php").should be_empty
    prefixes(symfony_app({"config/routes.yaml" => skipping + "b: {resource: '@Bundle/x.xml'}"}), "src/Skip.php").should be_empty
    {
      "b: {resource: routing.controllers}", "b: {resource: '../src/*'}", "b: {resource: '../{src,lib}'}", "b: {resource: '@App/Controller'}",
      "when@dev: {b: {resource: ../src/, prefix: /dev}}", "b: {resource: legacy.xml}",
    }.each do |other|
      prefixes(symfony_app({"config/routes.yaml" => skipping + other}), "src/Skip.php").should eq([""])
    end
    unreadable = "#{CONFIG}return Routes::config(['b' => ['resource' => '../../src/', 'prefix' => $p]]);"
    prefixes(symfony_app({"config/routes.yaml" => skipping, "config/routes/b.php" => unreadable}), "src/Skip.php").should eq([""])
    prefixes(symfony_app({"config/routes/b.php" => unreadable}), "src/Page.php").should eq([""])
    # An unfollowed routing file counts for what it imports.
    { {"x.php", [] of String}, {"b.php", [""]} }.each do |file, mounts|
      nested = {"config/parts/x.php" => "#{CONFIG}return Routes::config([]);", "config/parts/b.php" => closure("$r->import('../../src/', 'attribute');")}
      routes = {"config/routes.yaml" => skipping, "config/routes/c.php" => closure("$r->import('../parts/#{file}')->prefix($p);")}
      prefixes(symfony_app(nested.merge(routes)), "src/Skip.php").should eq(mounts)
    end
  end

  it "reads localized paths and keeps when@prod as an alternative to the shared import" do
    imports = symfony_app({"config/routes.yaml" => <<-YAML})
      about: {path: {en: /about, nl: /over}, methods: get}
      root: {path: ''}
      src: {resource: ../src/}
      when@prod:
        src: {resource: ../src/, prefix: /prod}
        live: {path: /live}
      when@dev: {dev: {path: /dev}}
      YAML
    paths(imports, "config/routes.yaml").should eq(["/about", "/over", "/", "/live"])
    prefixes(imports, "src/Page.php").should eq(["", "/prod"])
    mount = Noir::SymfonyRouteImports::Mount.new([Noir::SymfonyRouteImports::Import.new("/app/src", locale: "en")])
    {nil => true, "en" => true, "nl" => false}.each { |locale, served| mount.serves?(locale).should eq(served) }
  end

  it "leaves config/routes* alone when a Kernel loads it in its own way" do
    ping = closure("$r->add('ping', '/ping');")
    {
      "$r->import($this->getProjectDir().'/config/routes.php')->prefix('/v2');", "$dir = $this->getConfigDir(); $r->import($dir.'/routes.php')->prefix('/v2');",
      "$r->import('../config/{routes}.php')->prefix('/v2');", "$r->import('../config/{routes}/*.yaml');", "$this->load($r, '/v2');",
      "if ($p) { $this->own($r); }",
    }.each do |body|
      {"src/Kernel.php", "src/App.php"}.each do |file|
        imports = symfony_app({"config/routes.php" => ping, "config/routes/x.php" => ping, file => kernel(body)})
        imports.routing_file?("/app/config/routes.php").should be_false
        imports.routing_file?("/app/config/routes/x.php").should be_false
      end
    end
    known = {"$this->own($r);" => ["/ping"], "$r->import('../config/routes.php')->prefix('/v2');" => ["/v2/ping"]}
    known.each { |body, routes| served(symfony_app({"config/routes.php" => ping, "src/Kernel.php" => kernel(body)}), "config/routes.php").should eq(routes) }
    # Only the kernels of the same app count.
    other = symfony_app({"config/routes.php" => ping, "demo/config/routes.php" => ping, "demo/src/Kernel.php" => kernel("$this->load($r);")})
    served(other, "config/routes.php").should eq(["/ping"])
    served(other, "demo/config/routes.php").should be_empty
  end

  it "loads config/routes.php the way the Kernel of Symfony 5.1 to 5.3 does" do
    yaml = "$r->import('../config/{routes}/'.$this->environment.'/*.yaml'); $r->import('../config/{routes}/*.yaml'); if (is_file(\\dirname(__DIR__).'/config/routes.yaml')) { $r->import('../config/routes.yaml'); }"
    main = "$r->import('../src/Controller/', 'attribute')->prefix('/shop'); $r->add('p', '/ping');"
    [" else { $r->import('../config/{routes}.php'); }", " elseif (is_file($path = \\dirname(__DIR__).'/config/routes.php')) { (require $path)($r->withPath($path), $this); }"].each do |rest|
      app = {"src/Kernel.php" => kernel(yaml + rest), "config/routes.php" => closure(main), "config/routes/x.php" => closure("$r->add('x', '/x');")}
      imports = symfony_app(app)
      {prefixes(imports, "src/Controller/A.php"), served(imports, "config/routes.php"), served(imports, "config/routes/x.php")}.should eq({["/shop"], ["/ping"], [] of String})
      served(symfony_app(app.merge({"config/routes.yaml" => "a: {path: /a}"})), "config/routes.php").should be_empty
    end
  end

  it "mounts what a Kernel that imports its own attributes adds" do
    ["__FILE__", "__DIR__.'/Kernel.php'"].each do |own|
      imports = symfony_app({"src/Kernel.php"    => kernel("$r->import(#{own}, 'attribute'); $r->import(__DIR__.'/Controller/', 'attribute')->prefix('/kk'); $r->import('../config/routes.php'); $r->add('h', '/h');"),
                             "config/routes.php" => closure("$r->add('p', '/ping');")})
      {prefixes(imports, "src/Controller/A.php"), served(imports, "src/Kernel.php"), served(imports, "config/routes.php")}.should eq({["/kk"], ["/h"], ["/ping"]})
    end
  end

  it "keeps a certain prefix next to a conditional import" do
    imports = symfony_app({"config/routes.php" => closure("if ('dev' === $r->env()) { $r->import('../src/Admin/', 'attribute')->prefix('/dev'); } $r->import('../src/Admin/', 'attribute')->prefix('/adm');")})
    prefixes(imports, "src/Admin/B.php").should eq(["/adm"])
  end

  it "does not guess where an import it cannot follow mounts a routing file" do
    users = closure("$r->add('users', '/users'); $r->import('../../../src/', 'attribute');")
    {
      "$r->import('routes/admin/users.php')->prefix($_ENV['P']);", "$r->import($_SERVER['D'].'/routes/admin/users.php')->prefix('/admin');",
      "foreach (['users'] as $m) { $r->import(__DIR__.\"/routes/admin/$m.php\")->prefix('/admin'); }", "$r->import('routes/*/users.php')->prefix('/admin');", "",
    }.each do |body|
      {"config/routes/admin/users.php", "config/routes/dev/users.php"}.each do |file|
        imports = symfony_app({"config/routes.php" => closure(body.gsub("admin", file.split('/')[2])), file => users, "src/Page.php" => ""})
        imports.routing_file?("/app/#{file}").should be_false
        prefixes(imports, "src/Page.php").should eq([""])
      end
    end
    # The same for one the kernel loads as well, unless a type rules it out.
    open = "foreach ($p as $m) { $r->import($m%s)->prefix('/admin'); }"
    { {"", [] of String}, {", 'attribute'", ["/a"]} }.each do |type, routes|
      imports = symfony_app({"config/routes.php" => closure(open % type), "config/routes/a.php" => closure("$r->add('a', '/a');")})
      served(imports, "config/routes/a.php").should eq(routes)
    end
    served(symfony_app({"config/routes/prod/a.php" => closure("$r->add('a', '/a');")}), "config/routes/prod/a.php").should eq(["/a"])
  end

  it "keeps what YAML says of files a PHP import may mount elsewhere" do
    yaml = {"config/routing/api.yaml" => "a: {path: /a}\nc: {resource: ../../src/, prefix: /yaml}"}
    { {"$p", "/a", "/yaml"}, {"'/q'", "/q/a", "/q/yaml"} }.each do |prefix, route, controller|
      imports = symfony_app(yaml.merge({"config/routes.php" => closure("$r->import('routing/api.yaml')->prefix(#{prefix});")}))
      served(imports, "config/routing/api.yaml").should eq([route])
      prefixes(imports, "src/Page.php").should eq([controller])
    end
    # The import held in a variable is added last.
    held = closure("$i = $r->import('../src/')->prefix('/a'); $r->import('../src/')->prefix('/b');")
    prefixes(symfony_app({"config/routes.php" => held}), "src/Page.php").should eq([""])
  end

  it "serves each locale of a route under its own localized prefix only" do
    {"['en' => '/en', 'nl' => '/nl']", "['nl' => '/nl', 'en' => '/en']"}.each do |prefix|
      {
        "config/sub.php"  => "#{CONFIG}return Routes::config(['a' => ['path' => ['en' => '/about', 'nl' => '/over']], 't' => ['path' => '/terms', 'locale' => 'en'], 'p' => ['path' => '/p']]);",
        "config/sub.yaml" => "a: {path: {en: /about, nl: /over}}\nt: {path: /terms, defaults: {_locale: en}}\np: {path: /p}",
      }.each do |file, source|
        imports = symfony_app({"config/routes.php" => closure("$r->import('#{File.basename(file)}')->prefix(#{prefix});"), file => source})
        served(imports, file).sort!.should eq(%w[/en/about /en/p /en/terms /nl/over /nl/p])
      end
    end
  end

  it "does not guess a prefix for a locale it cannot read" do
    routes = "$r->add('a', '/a')->defaults($d); $r->add('b', '/b/{_locale?nl}'); $r->import('../src/', 'attribute')->locale('en');"
    imports = symfony_app({"config/routes.php" => closure("$r->import('sub.php')->prefix(['en' => '/en', 'nl' => '/nl']);"), "config/sub.php" => closure(routes)})
    served(imports, "config/sub.php").should eq(["/nl/b/{_locale?nl}"])
    prefixes(imports, "src/Page.php").should eq([""])
    served(symfony_app({"config/routes.php" => closure(routes)}), "config/routes.php").should eq(["/a", "/b/{_locale?nl}"])
  end

  it "does not load a bundle's config directory that no import names" do
    ping = closure("$r->add('ping', '/ping');")
    micro = "<?php class Kernel { use MicroKernelTrait; }"
    bundle = {"lib/AcmeBundle/config/routes.php" => ping, "lib/AcmeBundle/config/routes/x.php" => ping}
    {
      {"src/Kernel.php" => micro, "config/routes.php" => ping}, {"src/Kernel.php" => micro}, {"config/routes.php" => ping},
      {"src/Kernel.php" => micro, "lib/AcmeBundle/tests/TestKernel.php" => micro}, {"lib/AcmeBundle/src/AcmeBundle.php" => ""},
    }.each do |app|
      imports = symfony_app(bundle.merge(app))
      bundle.each_key { |file| imports.routing_file?("/app/#{file}").should be_false }
      imports.routing_file?("/app/config/routes.php").should eq(app.has_key?("config/routes.php"))
    end
    # Another app's kernel does.
    imports = symfony_app(bundle.merge({"src/Kernel.php" => micro, "lib/AcmeBundle/src/Kernel.php" => micro}))
    served(imports, "lib/AcmeBundle/config/routes.php").should eq(["/ping"])
  end

  it "loads the routing files of a directory under the import's prefix" do
    parts = {"%s/one.php" => closure("$r->add('one', '/one');"), "%s/sub/two.yaml" => "two: {path: /two}"}
    {"config/routes/admin", "config/parts"}.each do |dir|
      {
        "config/routes.php"  => closure("$r->import('#{dir.lchop("config/")}/', 'directory')->prefix('/p');"),
        "config/routes.yaml" => "p: {resource: #{dir.lchop("config/")}/, type: directory, prefix: /p}",
      }.each do |file, source|
        imports = symfony_app(parts.transform_keys(&.%(dir)).merge({file => source}))
        served(imports, "#{dir}/one.php").should eq(["/p/one"])
        served(imports, "#{dir}/sub/two.yaml").should eq(["/p/two"])
      end
    end
  end

  it "keeps the last route of a name, across files and formats" do
    route = ->(path : String) { closure("$r->add('home', '#{path}');") }
    imports = symfony_app({"config/routes/a.php" => route.call("/a"), "config/routes/b.yaml" => "home: {path: /b}", "config/routes/c.php" => route.call("/c")})
    %w[a.php b.yaml c.php].map { |file| served(imports, "config/routes/#{file}") }.should eq([[] of String, [] of String, ["/c"]])
    # Symfony versions differ on which of these two comes last.
    imports = symfony_app({"config/routes/10.php" => route.call("/a"), "config/routes/9.php" => route.call("/b")})
    %w[9.php 10.php].flat_map { |file| served(imports, "config/routes/#{file}") }.should be_empty
    # A name that is not known may be any of them, whichever file adds it.
    imports = symfony_app({"config/routes/a.php" => route.call("/a"), "config/routes/b.php" => closure("$r->add($n, '/b');")})
    %w[a.php b.php].map { |file| served(imports, "config/routes/#{file}") }.should eq([[] of String, ["/b"]])
    # YAML alone, and another app, are left as they are.
    imports = symfony_app({"config/routes/a.yaml" => "home: {path: /a}", "config/routes/b.yaml" => "home: {path: /b}", "alt/config/routes.php" => route.call("/c"), "alt/src/Kernel.php" => "<?php class Kernel { use MicroKernelTrait; }"})
    %w[config/routes/a.yaml config/routes/b.yaml alt/config/routes.php].flat_map { |file| served(imports, file) }.should eq(%w[/a /b /c])
  end
end
