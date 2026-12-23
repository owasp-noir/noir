require "file_utils"
require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/laravel"

class LaravelRouteIncludesHarness < Analyzer::Php::Laravel
  def mounts : Hash(String, Array(RouteMount))
    route_file_mounts
  end
end

# {prefix, middleware, unresolved} of every mount of `routes/<name>` when
# `routes/web.php` holds `web`, in an app with route files `files` and `extra`.
private def mounts_of(name : String, web : String, files : Array(String) = [name], extra : Hash(String, String) = {} of String => String) : Array(Tuple(String, Array(String), Bool))
  root = File.tempname("laravel_includes")
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(root)])
  locator = CodeLocator.instance
  locator.clear_all
  sources = {"composer.json" => "{}", "routes/web.php" => "<?php\nuse Illuminate\\Support\\Facades\\File;\nuse Illuminate\\Support\\Facades\\Route;\n#{web}\n"}
  files.each { |file| sources["routes/#{file}"] = "<?php\n" }
  sources.merge!(extra)
  sources.each do |path, content|
    full = File.join(root, path)
    Dir.mkdir_p(File.dirname(full))
    File.write(full, content)
    locator.register_file(full, content)
  end
  mounts = LaravelRouteIncludesHarness.new(options).mounts[Noir::PathScope.expand(File.join(root, "routes", name))]?
  (mounts || [] of Analyzer::Php::Laravel::RouteMount).map { |mount| {mount.prefix.strip('/'), mount.middleware, mount.unresolved} }
ensure
  CodeLocator.instance.clear_all
  FileUtils.rm_rf(root) if root
end

private def prefixes_of(name : String, web : String, files : Array(String) = [name]) : Array(String)
  mounts_of(name, web, files).map(&.[0])
end

describe "Laravel route file includes" do
  it "carries the prefix and middleware of the group around a loop" do
    mounts_of("m/a.php", <<-PHP).should eq([{"m", ["auth", "\u0001auth"], false}])
      Route::prefix('m')->middleware('auth')->group(function () {
          foreach (glob(__DIR__.'/m/*.php') ?: [] as $file) require $file;
      });
      PHP
  end

  it "reads a prefix assigned in the loop, and one per literal entry" do
    prefixes_of("m/a.php", "foreach (File::files(__DIR__.'/m') as $f) { $n = $f->getFilenameWithoutExtension(); Route::prefix(\"x-{$n}\")->group((string) $f); }").should eq(["x-a"])
    prefixes_of("a.php", "foreach (['en', 'fr'] as $l) { Route::prefix($l)->group(base_path('routes/a.php')); }").should eq(["en", "fr"])
    prefixes_of("a.php", "$file = dirname(__DIR__).'/routes/a.php'; Route::prefix('v')->group($file);").should eq(["v"])
  end

  it "marks a looped file whose group prefix does not evaluate" do
    mounts_of("m/a.php", "foreach (glob(__DIR__.'/m/*.php') as $f) { Route::prefix(Str::slug($f))->group($f); }").should eq([{"", [] of String, true}])
  end

  it "adds no mount for a loop that is not read" do
    {
      "foreach (config('x') as $f) { require $f; }",
      "foreach (scandir(__DIR__.'/m') as $f) { require __DIR__.'/m/'.$f; }",
      "foreach (glob(__DIR__.'/m/{a,b}.php', GLOB_BRACE) as $f) { require $f; }",
      "foreach (glob(env('DIR').'/m/*.php') as $f) { require $f; }",
      "foreach (glob(__DIR__.'/m/*.php') as $f) { $f = strtolower($f); require $f; }",
      "foreach (glob(__DIR__.'/m/*.php') as &$f) { require $f; }",
      "foreach (glob(__DIR__.'/m/*.php') as $f) { array_map(function ($f) { require $f; }, []); }",
      "foreach (App\\File::files(__DIR__.'/m') as $f) { require $f; }",
    }.each do |loop|
      prefixes_of("m/a.php", "Route::prefix('p')->group(function () { #{loop} });").should be_empty
    end
  end

  it "keeps a file the loop skips under what else loads it" do
    skip = "foreach (glob(__DIR__.'/m/*.php') as $f) { if (%s) { continue; } Route::prefix('p')->group($f); }"
    files = ["m/a.php", "m/b.php"]
    {"basename($f) === 'a.php'", "in_array(basename($f, '.php'), ['x', 'a'])"}.each do |test|
      prefixes_of("m/a.php", skip % test, files).should be_empty
      prefixes_of("m/b.php", skip % test, files).should eq(["p"])
    end
    unread = "#{skip % "str_contains($f, 'a')"} Route::prefix('q')->group(__DIR__.'/m/a.php');"
    prefixes_of("m/a.php", unread, files).should eq(["q"])
    prefixes_of("m/b.php", unread, files).should eq(["p"])
    {"str_contains($f, 'b.')", "!str_ends_with($f, 'a.php')", "pathinfo($f, PATHINFO_EXTENSION) !== 'php'"}.each_with_index do |test, i|
      prefixes_of("m/a.php", skip % test, files).should eq(["p"])
      prefixes_of("m/b.php", skip % test, files).should eq(i == 2 ? ["p"] : [] of String)
    end
  end

  it "takes no prefix from a loop with a test that is not read" do
    loop = "foreach (glob(__DIR__.'/m/*.php') as $f) { if (%s) { %s } Route::prefix('p')->group($f); }"
    {"is_link($f)", "str_contains($f, config('x'))", "$f > 'a' && $on"}.each do |test|
      prefixes_of("m/a.php", loop % {test, "continue;"}).should be_empty
      prefixes_of("m/a.php", loop % {test, "break;"}).should be_empty
    end
  end

  it "adds a provider's loop to what withRouting loads" do
    extra = {
      "bootstrap/app.php"         => "<?php\nreturn Application::configure()->withRouting(web: __DIR__.'/../routes/web.php', api: __DIR__.'/../routes/api.php')->create();\n",
      "app/Providers/ARoutes.php" => "<?php\nuse Illuminate\\Support\\Facades\\Route;\nclass ARoutes { public function boot() { foreach (glob(base_path('routes/*.php')) as $f) { Route::prefix('in')->group($f); } } }\n",
    }
    mounts_of("api.php", "", extra: extra).map(&.[0]).should eq(["api", "in"])
    mounts_of("web.php", "", [] of String, extra).map(&.[0]).should eq(["", "in"])
    extra["app/Providers/ARoutes.php"] = "<?php\nuse Illuminate\\Support\\Facades\\File;\nuse Illuminate\\Support\\Facades\\Route;\nclass ARoutes { public function boot() { foreach (File::allFiles(base_path('routes')) as $f) { Route::middleware('web')->group($f->getPathname()); } } }\n"
    mounts_of("api.php", "", extra: extra).map(&.[0]).should eq(["api", ""])
  end

  it "reads a provider that names a file before one that loops over it" do
    provider = "<?php\nuse Illuminate\\Support\\Facades\\Route;\nclass P { public function boot() { %s } }\n"
    loop = provider % "foreach (glob(base_path('routes/blog/*.php')) as $f) { $this->loadRoutesFrom($f); }"
    named = provider % "Route::prefix('api')->group(base_path('routes/blog/posts.php'));"
    { {loop, named}, {named, loop} }.each do |(first, second)|
      extra = {"app/Providers/A.php" => first, "app/Providers/Z.php" => second}
      mounts_of("blog/posts.php", "", extra: extra).map(&.[0]).should eq(["api", ""])
    end
  end

  it "reads no loop beside withRouting files that are not read" do
    extra = {"bootstrap/app.php" => "<?php\nreturn Application::configure()->withRouting(web: glob(__DIR__.'/../routes/m/*.php'), then: function () { foreach (glob(base_path('routes/m/*.php')) as $f) { Route::prefix('e')->group($f); } })->create();\n"}
    mounts_of("m/a.php", "", extra: extra).should be_empty
  end

  it "adds a second mount only where the file is certainly loaded again" do
    load = "Route::prefix('%s')->group(function () { %s __DIR__.'/a.php'; });"
    prefixes_of("a.php", load % {"x", "require"} + load % {"y", "require"}).should eq(["x", "y"])
    prefixes_of("a.php", load % {"x", "require_once"} + load % {"y", "require_once"}).should eq(["x"])
    prefixes_of("a.php", "if (config('v')) { #{load % {"x", "require"}} } else { #{load % {"y", "require"}} }").should eq(["x"])
    prefixes_of("a.php", "#{load % {"x", "require"}} function unused() { #{load % {"y", "require"}} }").should eq(["x"])
    prefixes_of("a.php", load % {"x", "require"} + "if ($v) { return; }" + load % {"y", "require"}).should eq(["x"])
    # A `return` whose own expression loads the files does not skip them.
    prefixes_of("a.php", "return tap($app, function () { #{load % {"x", "require"}} #{load % {"y", "require"}} });").should eq(["x", "y"])
  end

  it "ends on route files that load each other" do
    prefixes_of("web.php", "Route::prefix('x')->group(function () { require __DIR__.'/web.php'; });", [] of String).should be_empty
  end
end
