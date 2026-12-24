require "file_utils"
require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/codeigniter"

private ROUTES = "app/Config/Routes.php"

# Writes `files` to an app and returns "METHOD url" for each endpoint of
# `target`, in emission order. A route whose prefix was not read ends in "!",
# and one that may not be registered in "?".
private def ci4_routes(files : Hash(String, String), target : String = ROUTES, options = create_test_options) : Array(Endpoint)
  dir = File.tempname("noir_codeigniter_values")
  CodeLocator.instance.clear_all
  files.each do |relative, source|
    path = File.join(dir, relative)
    Dir.mkdir_p(File.dirname(path))
    File.write(path, "<?php\n#{source}")
    CodeLocator.instance.register_file(path, "<?php\n#{source}")
  end
  Analyzer::Php::CodeIgniter.new(options).analyze_file(File.join(dir, target))
ensure
  CodeLocator.instance.clear_all
  FileUtils.rm_rf(dir) if dir
end

private def ci4_urls(files : Hash(String, String), target : String = ROUTES) : Array(String)
  ci4_routes(files, target).map do |e|
    marks = e.resolution || {} of String => String
    "#{e.method} #{e.url}#{"!" if marks["prefix"]? == "unresolved"}#{"?" if marks["registration"]? == "unresolved"}"
  end
end

# What one group prefix expression comes to, after the `setup` statements.
private def ci4_prefix(expr : String, setup : String = "", files = {} of String => String) : String
  routes = "#{setup}\n$routes->group(#{expr}, function ($routes) { $routes->get('r', 'A::b'); });"
  ci4_urls(files.merge({ROUTES => routes})).join(" ")
end

describe "CodeIgniter route values" do
  it "evaluates a prefix written as an expression" do
    {
      "'a' . '/' . 'b'"      => "GET /a/b/r",
      "('a' . ('/b')) . '/'" => "GET /a/b/r",
      "NAME"                 => "GET /n/r",
      "\\NAME . '/x'"        => "GET /n/x/r",
      "\"p/{$v}/${v}/$v\""   => "GET /p/n/w/n/w/n/w/r",
      "$v . \"/$v-x\""       => "GET /n/w/n/w-x/r",
      "'item/(:num)/' . $v"  => "GET /item/{num}/n/w/r",
      "'(\\d+)/' . NAME"     => "GET /(\\d+)/n/r",
      "''"                   => "GET /r",
    }.each { |expr, expected| ci4_prefix(expr, "const OTHER = 'o', NAME = 'n'; $v = NAME . '/w';").should eq(expected) }
  end

  it "leaves a prefix it cannot read out and marks its routes" do
    {
      "config('App')->prefix" => "",
      "env('P')"              => "",
      "'a/' . env('P')"       => "",
      "UNKNOWN"               => "",
      "ENVIRONMENT"           => "defined('ENVIRONMENT') || define('ENVIRONMENT', 'x');",
      "Foo\\NAME"             => "const NAME = 'n';",
      "Vendor\\Api::PREFIX"   => "",
      "$a ?: 'b'"             => "$a = 'a';",
      "$cond ? 'a' : 'b'"     => "$cond = 'a';",
      "\"a\\n\" . 'b'"        => "",
      "TWICE"                 => "define('TWICE', 'a'); define('TWICE', 'b');",
      "COND"                  => "if (PHP_OS === 'x') { define('COND', 'a'); }",
      "SHORT"                 => "PHP_DEBUG && define('SHORT', 'a');",
      "GUARD"                 => "defined('OTHER') || define('GUARD', 'a');",
      "IMPORTED"              => "use const Lib\\IMPORTED; define('IMPORTED', 'a');",
      "LOOP_A"                => "const LOOP_A = LOOP_B; const LOOP_B = LOOP_A;",
      "$branch"               => "$branch = 'a'; if (PHP_OS === 'x') $branch = 'b';",
      "$loop"                 => "$loop = 'a'; foreach (['b'] as $loop) {}",
      "$pair"                 => "$pair = 'a'; [$pair, $o] = ['b', 'c'];",
      "$ref"                  => "$ref = 'a'; $r = &$ref; $r = 'b';",
      "$arg"                  => "$arg = 'a'; settype($arg, 'integer');",
      "$app"                  => "$app = 'a'; $app .= 'b';",
      "$glob"                 => "$glob = 'a'; function f() { global $glob; }",
      "$unset"                => "$unset = 'a'; unset($unset);",
      "$ext"                  => "$ext = 'a'; extract(['ext' => 'b']);",
      "$dyn"                  => "$dyn = 'a'; $n = 'dyn'; $$n = 'b';",
      "$inc"                  => "$inc = 'a'; require 'other.php';",
      "$late"                 => "",
    }.each { |expr, setup| {expr, ci4_prefix(expr, setup)}.should eq({expr, "GET /r!"}) }
  end

  it "keeps a `{name}` placeholder for an unknown variable of a lone literal" do
    ci4_prefix("\"t/{$lang}\"").should eq("GET /t/{lang}/r")
    ci4_urls({ROUTES => "$v = 'v1'; $routes->get(\"$v/$id\", 'A::b');"}).should eq(["GET /v1/{id}"])
  end

  it "sees a variable in a closure only when it is captured" do
    body = "$routes->group('g', function (ARGS) USE { $routes->group($v, function ($routes) { $routes->get('r', 'A::b'); }); });"
    {
      {"$routes", "use ($v)"}       => "GET /g/a/r",
      {"$routes", ""}               => "GET /g/r!",
      {"$routes, $v = 'x'", ""}     => "GET /g/r!",
      {"$routes", "use (&$v)"}      => "GET /g/r!",
      {"$routes", "use ($v): void"} => "GET /g/a/r",
    }.each do |(args, use), expected|
      ci4_urls({ROUTES => "$v = 'a'; #{body.sub("ARGS", args).sub("USE", use)} $v = 'z';"}).should eq([expected])
    end
    ci4_urls({ROUTES => "$v = 'a'; $routes->group('g', fn ($routes) => $routes->get($v, 'A::b'));"}).should eq(["GET /g/a"])
  end

  it "reports no route for a path it cannot read" do
    ci4_urls({ROUTES => <<-PHP}).should be_empty
      $routes->get(UNKNOWN . '/a', 'A::b');
      $routes->match(['get'], 'a/' . UNKNOWN, 'A::b');
      $routes->add($x, 'A::b');
      $routes->resource('photos/' . UNKNOWN);
      $routes->presenter(env('P'));
      PHP
  end

  it "reads app/Config/Constants.php before the file's own constants" do
    constants = {"app/Config/Constants.php" => "defined('P') || define('P', 'app'); if (X) { define('Q', 'q'); }"}
    ci4_prefix("P", "", constants).should eq("GET /app/r")
    ci4_prefix("P", "define('P', 'own');", constants).should eq("GET /app/r")
    ci4_prefix("Q", "define('Q', 'own');", constants).should eq("GET /r!")
  end

  it "reads no constant that a file run earlier may have set" do
    guarded = "defined('P') || define('P', 'fallback');"
    constants = {"app/Config/Constants.php" => guarded}
    {
      {"public/index.php", "define('FCPATH', __DIR__);"}               => "GET /fallback/r",
      {"public/index.php", "define('P', 'real');"}                     => "GET /r!",
      {"public/index.php", "const A = 'a', P = 'real';"}               => "GET /r!",
      {"public/index.php", "if (X) { define('P', 'real'); }"}          => "GET /r!",
      {"public/index.php", "foreach ($c as $k => $v) define($k, $v);"} => "GET /r!",
      {"bootstrap.php", "define('P', 'real');"}                        => "GET /r!",
      {"app/Config/Paths.php", "define('P', 'real');"}                 => "GET /r!",
      {"app/Config/App.php", "define('P', 'late');"}                   => "GET /fallback/r",
      {"app/Config/App.php", "$x = ['P' => 'late'];"}                  => "GET /fallback/r",
    }.each do |(file, code), expected|
      {file, code, ci4_prefix("P", "", constants.merge({file => code}))}.should eq({file, code, expected})
    end
    ci4_prefix("P", guarded, {"app/Config/App.php" => "define('P', 'early');"}).should eq("GET /r!")
    ci4_prefix("P", guarded).should eq("GET /fallback/r")
  end

  it "keeps constants of the same name in two routes files apart" do
    group = "$routes->group(P, function ($routes) { $routes->get('r', 'A::b'); });"
    module_file = "modules/Blog/Config/Routes.php"
    namespaced = {ROUTES => "const P = 'app'; #{group}", module_file => "namespace Blog\\Config; const P = 'blog'; #{group}"}
    ci4_urls(namespaced).should eq(["GET /app/r"])
    ci4_urls(namespaced, module_file).should eq(["GET /blog/r"])

    # Both global: the app's file runs first and the second definition fails.
    global = {ROUTES => "const P = 'app'; #{group}", module_file => "const P = 'blog'; #{group}"}
    ci4_urls(global).should eq(["GET /app/r"])
    ci4_urls(global, module_file).should eq(["GET /r!"])
  end

  it "reads class constants the app declares" do
    files = {
      "app/Config/Api.php"       => "namespace Config; use App\\Paths; class Api { const PREFIX = self::ROOT . '/v6'; final public const string ROOT = Paths::BASE; }",
      "app/Paths.php"            => "namespace App; class Paths { const BASE = 'base'; }",
      "app/Child.php"            => "namespace App; class Child extends Paths { const OWN = parent::BASE; }",
      "app/Config/Moved.php"     => "namespace Other; class Moved { const P = 'p'; }",
      "app/Config/Constants.php" => "",
    }
    ci4_prefix("Api::PREFIX", "use Config\\Api;", files).should eq("GET /base/v6/r")
    ci4_prefix("\\App\\Paths::BASE", "", files).should eq("GET /base/r")
    {"\\App\\Child::BASE", "\\App\\Child::OWN", "\\Config\\Moved::P", "\\Config\\Api::class"}.each do |expr|
      {expr, ci4_prefix(expr, "", files)}.should eq({expr, "GET /r!"})
    end
  end

  it "bounds an expression that expands without end" do
    setup = "$v0 = 'x'; " + (1..7).join(" ") { |i| "$v#{i} = #{(["$v#{i - 1}"] * 60).join(" . ")};" }
    ci4_prefix("$v7", setup).should eq("GET /r!")
  end

  it "keeps a group's routes out of the scope around it" do
    ci4_urls({ROUTES => <<-PHP}).should eq(["GET /o/in/s!", "GET /o/r!", "GET /o/t", "GET /a/x", "GET /a/y", "GET /z"])
      $routes->group('o', function ($routes) {
          $routes->group(env('P'), ['filter' => ['a' => ['b', ['c']]]], function ($routes) {
              $routes->get('r', 'A::b');
              $routes->group('in', fn ($routes) => $routes->get('s', 'A::b'));
          });
          $routes->get('t', 'A::b');
      });
      $routes->group('a', array('filter' => 'x'), static fn ($routes) => [$routes->get('x', 'A::b'), $routes->get('y', 'A::b')]);
      $routes->get('z', 'A::b');
      PHP
  end

  it "applies the resource options a variable holds" do
    {
      "$opts = ['only' => ['index']];"                      => ["GET /p/ph", "GET /lit"],
      "$opts = array('only' => 'index');"                   => ["GET /p/ph", "GET /lit"],
      "$opts = ['only' => 'index,new', 'except' => 'new'];" => ["GET /p/ph", "GET /lit"],
    }.each do |setup, expected|
      ci4_urls({ROUTES => "const P = 'p'; #{setup} $routes->resource(P . '/ph', $opts); $routes->resource('lit', $opts);"}).should eq(expected)
    end
  end

  it "reports no action when the options of an evaluated path cannot be read" do
    {"$opts", "config('Api')->options", "['only' => $actions]", "['only' => ['index', $action]]", "[...$opts]", "[KEY => 'index']"}.each do |options|
      urls = ci4_urls({ROUTES => "const P = 'p'; if (X) { $opts = ['only' => ['index']]; } $routes->resource(P . '/ph', #{options}); $routes->presenter(P, #{options});"})
      {options, urls}.should eq({options, [] of String})
    end
  end

  it "marks the actions of a literal path when its options cannot be read" do
    all = ["GET /ph?", "GET /ph/new?", "POST /ph?", "GET /ph/{id}?", "GET /ph/{id}/edit?", "PUT /ph/{id}?", "PATCH /ph/{id}?", "DELETE /ph/{id}?"]
    only = "$opts = ['only' => ['index']];"
    {
      {"", "config('Api')->options"}                                    => all,
      {"", "OPTIONS"}                                                   => all,
      {"", "...$rest"}                                                  => all,
      {"", "[KEY => ['index']]"}                                        => all,
      {"", "[\"$key\" => ['index']]"}                                   => all,
      {"", "['except' => [\"$action\"]]"}                               => all,
      {"$opts = []; $opts['only'] = ['index'];", "$opts"}               => all,
      {"#{only} $opts = array_merge($opts, []);", "$opts"}              => all,
      {"#{only} if (X) { $opts = []; }", "$opts"}                       => all,
      {"#{only} $routes->group('g', fn ($r) => $opts[] = 1);", "$opts"} => all,
      {"", "['only' => ['index']] + $opts"}                             => ["GET /ph?"],
      # Read in full: nothing to mark.
      {only, "$opts"}                                  => ["GET /ph"],
      {"", "['only' => 'index', 'filter' => $filter]"} => ["GET /ph"],
      {"", "options: ['only' => ['index']]"}           => ["GET /ph"],
    }.each do |(setup, options), expected|
      {setup, options, ci4_urls({ROUTES => "#{setup} $routes->resource('ph', #{options});"})}.should eq({setup, options, expected})
    end
    ci4_urls({ROUTES => "$routes->resource('ph');"}).should eq(all.map(&.rchop('?')))
    ci4_urls({ROUTES => "$routes->presenter('ph', $opts);"}).should contain("POST /ph/create?")
    ci4_urls({ROUTES => "$routes->resource(options: ['only' => ['index']], name: 'ph');"}).should eq(["GET /ph"])
  end

  it "does not tell apart variables of one name in two scopes" do
    urls = ci4_urls({ROUTES => <<-PHP})
      $opts = ['only' => ['index']];
      $routes->resource('y', $opts);
      $routes->group('two', function ($routes) {
          $opts = ['only' => ['create']];
          $routes->resource('x', $opts);
      });
      PHP
    urls.should contain("GET /y?")
    urls.should contain("POST /two/x?")
    urls.select { |url| !url.ends_with?('?') }.should be_empty
  end

  it "runs a closure in a variable under each group that names it" do
    body = "function ($routes) { $routes->get('in', 'A::b'); };"
    {
      "$cb = static #{body} $routes->group('x', $cb); $routes->group('y', ['filter' => 'f'], $cb);"                        => ["GET /x/in", "GET /y/in"],
      "$cb = #{body} $routes->group('x', $cb); $cb = fn ($routes) => $routes->get('b', 'A::b'); $routes->group('y', $cb);" => ["GET /x/in", "GET /y/b"],
      "$v = 'v'; $cb = function ($routes) use ($v) { $routes->get($v, 'A::b'); }; $v = 'w';" \
      "$routes->group('o', function ($routes) use ($cb) { $routes->group('x', $cb); $routes->environment('testing', $cb); });" => ["GET /o/x/v", "GET /o/v"],
      # Also run without the group.
      "$cb = #{body} $routes->group('x', $cb); $cb($routes);"                                => ["GET /in!"],
      "$cb = #{body} $routes->group('x', $cb); foreach ([$cb] as $each) { $each($routes); }" => ["GET /x/in", "GET /in!"],
      # Which closure runs is not known.
      "$cb = #{body} if (X) { $cb = null; } $routes->group('x', $cb);" => ["GET /in!"],
    }.each { |source, expected| {source, ci4_urls({ROUTES => source})}.should eq({source, expected}) }
  end

  it "bounds closures that run each other" do
    chain = (1..28).join(" ") { |i| "$c#{i} = function ($routes) use ($c#{i - 1}) { $routes->group('p', $c#{i - 1}); $routes->group('q', $c#{i - 1}); };" }
    ci4_urls({ROUTES => "$c0 = function ($routes) { $routes->get('r', 'A::b'); }; #{chain} $routes->group('x', $c28);"}).size.should be <= 500
    ci4_urls({ROUTES => "$cb = null; $cb = function ($routes) use ($cb) { $routes->get('r', 'A::b'); $routes->group('p', $cb); }; $routes->group('x', $cb);"})
      .should eq(["GET /x/r", "GET /r!"])
  end

  it "reads the named arguments of a group" do
    ci4_urls({ROUTES => <<-PHP}).should eq(["GET /named/a", "GET /late/b", "GET /mixed/c"])
      $routes->group(name: 'named', callback: function ($routes) { $routes->get('a', 'A::b'); });
      $routes->group(callback: fn ($routes) => $routes->get('b', 'A::b'), name: 'late');
      $routes->group('mixed', callback: function ($routes) { $routes->get('c', 'A::b'); });
      PHP
  end

  it "marks the routes of a function that a group may run" do
    {
      "$routes->group('x', 'admin');"                                               => ["GET /top", "GET /in!"],
      "$routes->group('x', admin(...));"                                            => ["GET /top", "GET /in!"],
      "$routes->group('x', $unknown);"                                              => ["GET /top", "GET /in!"],
      "$routes->group('x', function ($routes) { admin($routes); });"                => ["GET /top", "GET /in!"],
      "$routes->group('admin', function ($routes) { $routes->get('x', 'A::b'); });" => ["GET /admin/x", "GET /top", "GET /in"],
      "admin($routes);"                                                             => ["GET /top", "GET /in"],
    }.each do |group, expected|
      source = "#{group} $routes->get('top', 'A::b'); function admin($routes) { $routes->get('in', 'A::b'); }"
      {group, ci4_urls({ROUTES => source})}.should eq({group, expected})
    end
  end

  it "resolves no handler when the group's namespace is unknown" do
    options = create_test_options
    options["include_callee"] = YAML::Any.new(true)
    files = {
      "app/Controllers/Home.php" => "namespace App\\Controllers; class Home { public function index() { Helper::run(); } }",
      ROUTES                     => "$routes->group(K, $opts, function ($routes) { $routes->get('a', 'Home::index'); });\n" \
                "$routes->group('k', ['filter' => 'x'], function ($routes) { $routes->get('b', 'Home::index'); });",
    }
    ci4_routes(files, options: options).map(&.callees.map(&.name)).should eq([[] of String, ["Helper::run"]])
  end
end
