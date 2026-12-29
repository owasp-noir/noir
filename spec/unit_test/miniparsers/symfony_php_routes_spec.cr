require "spec"
require "../../../src/miniparsers/symfony_php_routes"

private CONFIGURATOR = "use Symfony\\Component\\Routing\\Loader\\Configurator\\RoutingConfigurator;\n"
private UNREADABLE   = Noir::SymfonyPhpRoutes::UNREADABLE

private def entries(source : String, file : String = "/app/config/routes.php")
  Noir::SymfonyPhpRoutes.new("<?php\n#{source}", file).entries
end

# The certain routes of a routing closure's body, as {name, path} pairs.
private def fluent(body : String)
  entries("#{CONFIGURATOR}return static function (RoutingConfigurator $r) {\n#{body}\n};").not_nil!.compact_map do |entry|
    next unless entry.certain
    path = entry.value.as_h?.try(&.[YAML::Any.new("path")]?)
    {entry.name, path.as_s? || path.as_h.map { |locale, text| "#{locale}=#{text}" }.join(' ')} if path
  end
end

private def imports(body : String)
  entries("#{CONFIGURATOR}return function (RoutingConfigurator $r) { #{body} };").not_nil!
end

# The resource of an import that is not certain, `*` for each unknown part.
private def open_resource(body : String)
  found = imports(body).select { |entry| entry.value.as_h.has_key?(YAML::Any.new("resource")) }
  found.map(&.certain).should eq([false])
  found.first.value["resource"].as_s.gsub('\0', '*')
end

describe Noir::SymfonyPhpRoutes do
  it "reads an array's literals and marks what is not one" do
    found = entries(<<-'PHP').not_nil!
      namespace Symfony\Component\Routing\Loader\Configurator;
      use App\Page;
      return Routes::config([
          'a' => ['path' => '/a'."/{id<\d+>}", 'controller' => [Page::class, 'show']],
          'b' => ['path' => "/b/$id", 'methods' => [\Symfony\Component\HttpFoundation\Request::METHOD_PUT, X::PUT]],
          'c' => ['path' => '/c', ...$defaults],
          'c2' => array('path' => 'C:\\x', 'controller' => Page::class.'::list'),
          'when@test' => ['d' => ['resource' => __DIR__.'/x', 'trailing_slash_on_root' => false]],
      ]);
      PHP
    found.map(&.name).should eq(["a", "b", "c", "c2", "d"])
    found.map(&.line).should eq([5, 6, 7, 8, 9])
    found.map(&.environment).should eq([nil, nil, nil, nil, "test"])
    found[0].value["path"].should eq("/a/{id<\\d+>}")
    found[0].value["controller"].should eq(["App\\Page", "show"])
    found[1].value["path"].should eq(UNREADABLE)
    found[1].value["methods"].should eq(["PUT", UNREADABLE])
    found[2].value.should eq({"path" => "/c"})
    found.map(&.certain).should eq([true, true, false, true, true])
    found[3].value["path"].should eq("C:\\x")
    found[3].value["controller"].should eq("App\\Page::list")
    found[4].value["resource"].should eq("/app/config/x")
    found[4].value["trailing_slash_on_root"].as_bool.should be_false
  end

  it "doubts an entry that an unpacked array or a computed key may redefine" do
    listed = ->(items : String) { entries("return \\Symfony\\Component\\Routing\\Loader\\Configurator\\Routes::config([#{items}]);").not_nil!.map { |entry| {entry.name, entry.certain} } }
    route = "['path' => '/a']"
    listed.call("'a' => #{route}, ...$extra, 'b' => #{route}").should eq([{"a", false}, {"\0", false}, {"b", true}])
    listed.call("'when@prod' => ['a' => #{route}], ...$extra").should eq([{"a", false}, {"\0", false}])
    listed.call("'app_a' => #{route}, 'b' => #{route}, 'app_'.$x => #{route}").should eq([{"app_a", false}, {"b", true}, {"app_\0", true}])
  end

  it "refuses the config/routes.php of other frameworks" do
    entries("return ['home' => ['path' => '/', 'handler' => 'x']];").should be_nil
    entries("return ['debug' => true];").should be_nil
    entries("return function (RoutingConfigurator $r) { $r->add('a', '/a'); };").should be_nil
    entries("return function ($r) { $r->add('/a', '/b'); };").should be_nil
    entries("return function ($r) { $r->add('a', '/a'); $r->get('b', '/b'); };").should be_nil
    entries("return function ($r, $x) { $r->add('a', '/a'); };").should be_nil
    entries("use Cake\\Routing\\RouteBuilder;\nreturn function (RouteBuilder $r) { $r->add('a', '/a'); };").should be_nil
    entries("return Routes::config(['a' => ['path' => '/a']]);").should be_nil
    entries("$routes->get('/', 'Home::index');").should be_nil
    entries("if ($x) { return []; }\nreturn ['a' => ['path' => '/a']];").should be_nil
  end

  it "follows collections, aliases and routes held in variables" do
    fluent(<<-PHP).should eq([{"a_x", "/a/x"}, {"a_b_y", "/a/b/y"}, {"c_z", "en=/en/z nl=/nl/z"}, {"w", "/w"}])
      $c = $r->collection('a_');
      $x = $c->add('x', 'x');
      $x->methods(['GET']);
      $same = $c;
      $same->collection('b_')->prefix('b/')->add('y', '/y');
      $c->prefix('/a');
      $r->collection('c_')->prefix(['en' => '/en', 'nl' => '/nl'])->add('z', '/z');
      $r->add('w', '/w');
      PHP
  end

  it "drops what a condition, another function or a clash of names leaves open" do
    fluent("$c = $r->collection()->prefix('/a'); $c->add('x', '/x'); if ($p) { $c->prefix('/b'); }").should be_empty
    fluent("$c = $r->collection()->prefix('/a'); $c->add('x', '/x'); helper($c);").should be_empty
    fluent("$c = $r->collection()->prefix($p); $c->add('x', '/x');").should be_empty
    fluent("$c = $p ? $r->collection('a') : $r; $c->add('x', '/x');").should be_empty
    fluent("helper($r); foreach ($p as $q) { $r->add('x', '/x'); } $r->add('y', '/y');").should eq([{"y", "/y"}])
    fluent("$r->add('x', '/x'); if ('dev' !== $r->env()) { return; } $r->add('y', '/y');").should eq([{"x", "/x"}])
  end

  it "reads an import's options and what is known of one it cannot follow" do
    found = imports("$r->import('../src/', type: 'attribute', exclude: ['../src/A/'])->prefix('/p', false)->namePrefix('n_')->methods(['GET']);").first
    found.certain.should be_true
    found.value.should eq({"resource" => "../src/", "type" => "attribute", "exclude" => ["../src/A/"], "prefix" => "/p",
                           "trailing_slash_on_root" => false, "name_prefix" => "n_", "methods" => ["GET"]})
    open_resource("if ($r->env()) { $r->import('../src/', 'attribute'); }").should eq("../src/")
    open_resource("$r->import('../src/')->prefix('/a')->prefix('/b');").should eq("../src/")
    open_resource("foreach ($p as $m) { $r->import(__DIR__.\"/x/$m.php\"); }").should eq("/app/config/x/*.php")
    open_resource("if ($x) { return; } $r->import(dir($p).'/x.php');").should eq("*/x.php")
    open_resource("if ($x) { $r->import($a ? 'a' : 'b'.'c'); }").should eq("*")
    open_resource("helper($r);").should eq("*")
    imports("$r->import($dir.'/src/', 'attribute');").first.value["resource"].should eq("\0/src/")
  end

  it "tells the declarations whose place in the collection is not known" do
    held = imports(<<-PHP).map { |entry| entry.group != 0 }
      $i = $r->import('../src/');
      $c = $r->collection();
      $c->add('a', '/a');
      $c->collection()->add('b', '/b');
      $x = $r->add('c', '/c');
      $r->collection()->add('d', '/d');
      PHP
    held.should eq([true, true, true, false, false])
  end

  it "keeps the name of a route that a condition or an alias may take" do
    names = imports("if ($p) { $r->add('a', '/a'); } $r->alias('b', 'c');").map { |entry| {entry.name, entry.certain} }
    names.should eq([{"a", false}, {"b", false}])
  end

  it "reads a closure whose parameter has no type" do
    {"function ($r) { $r->add('a', '/a'); }", "static fn (mixed $r) => $r->add('a', '/a')"}.each do |closure|
      entries("return #{closure};").not_nil!.map { |entry| {entry.name, entry.certain} }.should eq([{"a", true}])
    end
  end

  it "marks what is not known of a name" do
    names = ->(body : String) { imports(body).compact_map { |entry| entry.name.try(&.gsub('\0', '*')) } }
    names.call("$n = 'a'; $r->add('a', '/a'); $r->add($n, '/b'); $r->add('b_'.$n, '/c'); $r->collection($n)->add('d', '/d');").should eq(%w[a * b_* *d])
    names.call("if ($p) { $c = $r->collection('c_'); $c->add('a', '/a')->add($n, '/b'); }").should eq(%w[*a **])
    names.call("$r->add('a', '/a'); more($r);").should eq(%w[a *])
    # A loop over a literal array only takes names from it.
    names.call("foreach (['a' => '/a', 'b' => '/b'] as $n => $p) { $r->add($n, $p); }").should eq(%w[a b])
    names.call("foreach (['a', 'b'] as $n) { $r->add($n, '/'); }").should eq(%w[a b])
    names.call("foreach (['a', 'b'] as $n) { $n = 'c'; $r->add($n, '/'); }").should eq(%w[*])
    names.call("foreach (['a', ...$q] as $n) { $r->add($n, '/'); }").should eq(%w[*])
  end

  it "does not recurse without bound" do
    deep = 20_000
    entries("return ['a' => ['path' => #{"[" * deep}#{"]" * deep}]];").not_nil!.first.value.should be_a(YAML::Any)
    fluent("$c = $r;\n#{"$c = $c->collection();\n" * deep}$c->add('x', '/x');").should eq([{"x", "/x"}])
  end

  it "reads a Kernel's own routes past the trait's rules" do
    kernel = ->(body : String) do
      source = "namespace App;\n#{CONFIGURATOR}class Kernel { use MicroKernelTrait { configureRoutes as own; }\n" \
               "function configureRoutes(RoutingConfigurator $r): void { #{body} $r->add('k', '/k'); } }"
      Noir::SymfonyPhpRoutes.new("<?php\n#{source}", "/app/src/Kernel.php").tap(&.entries.not_nil!.last.name.should(eq("k")))
    end
    kernel.call("$this->own($r);").loads_defaults?.should be_true
    kernel.call("$this->own($r);").replaces_defaults?.should be_false
    kernel.call("$this->other($r);").loads_defaults?.should be_false
    kernel.call("if ($p) { $this->own($r); }").loads_defaults?.should be_false
    kernel.call("").replaces_defaults?.should be_true
    entries("class Kernel {}", "/app/src/Kernel.php").should be_nil
  end
end
