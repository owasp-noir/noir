require "file_utils"
require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/laravel"

class LaravelValuesHarness < Analyzer::Php::Laravel
  def value(expr : String, scope : ValueScope) : String?
    eval_php_string(expr, scope)
  end

  def group_prefix(prelude : String, scope : ValueScope) : String?
    extract_group_prefix(prelude, scope)
  end

  def var_at(name : String, content : String, marker : String) : String?
    parser = Noir::PhpBlockParser.new(content)
    scope = ValueScope.new("/nowhere/routes/web.php", {} of String => String, vars: variable_table(content, parser), parser: parser, at: content.index!(marker))
    php_variable(name, scope, 0)
  end
end

describe "Laravel route values" do
  root = File.tempname("laravel_values")
  Dir.mkdir_p(File.join(root, "app"))
  File.write(File.join(root, "composer.json"), %({"autoload":{"psr-4":{"App\\\\":"app/"}}}))
  File.write(File.join(root, "app", "Paths.php"), <<-PHP)
    <?php
    namespace App;

    class Paths
    {
        const BASE = 'v2';
        const NESTED = self::BASE . '/n';
        final public const string TYPED = 'typed', OTHER = 'other';
        const LOOP_A = self::LOOP_B;
        const LOOP_B = self::LOOP_A;
        const RUNTIME = PHP_VERSION;
    }
    PHP
  File.write(File.join(root, "app", "Base.php"), "<?php\nnamespace App;\n\nclass Base\n{\n    const BASE = 'v2';\n}\n")
  File.write(File.join(root, "app", "HasV.php"), "<?php\nnamespace App;\n\ninterface HasV\n{\n    const IV = 'iv';\n}\n")
  File.write(File.join(root, "app", "WithTrait.php"), "<?php\nnamespace App;\n\ntrait WithTrait\n{\n    const TR = 'tr';\n}\n")
  File.write(File.join(root, "app", "Child.php"), "<?php\nnamespace App;\n\nclass Child extends Base implements HasV\n{\n    use WithTrait;\n    const OWN = 'own/' . parent::BASE;\n}\n")
  File.write(File.join(root, "app", "VendorChild.php"), "<?php\nnamespace App;\n\nclass VendorChild extends \\Vendor\\Thing implements HasV\n{\n}\n")
  File.write(File.join(root, "app", "Ver.php"), <<-PHP)
    <?php
    namespace App;

    enum Ver: string
    {
        case V3 = 'v3';
        const LABEL = 'label';
    }
    PHP

  # Source reads go through CodeLocator's registry, which other specs reset;
  # register the class files before every example so the order of the suite
  # does not matter.
  class_files = Dir.glob(File.join(root, "app", "*.php"))
  before_each do
    class_files.each { |path| CodeLocator.instance.register_file(path, File.read(path)) }
  end

  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(root)])
  analyzer = LaravelValuesHarness.new(options)
  route_file = File.join(root, "routes", "web.php")
  imports = {"Paths" => "App\\Paths", "P" => "App\\Paths", "Ver" => "App\\Ver", "Child" => "App\\Child", "VendorChild" => "App\\VendorChild"}
  scope = Analyzer::Php::Laravel::ValueScope.new(route_file, imports)

  it "reads literals, concatenation and parentheses" do
    analyzer.value("'v1'", scope).should eq("v1")
    analyzer.value("'a' . ('b' . \"c\")", scope).should eq("abc")
    analyzer.value("\"v{$x}\"", scope).should eq("v{$x}")
  end

  it "reads class constants through imports, aliases and FQCNs" do
    analyzer.value("Paths::BASE", scope).should eq("v2")
    analyzer.value("P::BASE . '/al'", scope).should eq("v2/al")
    analyzer.value("\\App\\Paths::NESTED", scope).should eq("v2/n")
    analyzer.value("Paths::TYPED . Paths::OTHER", scope).should eq("typedother")
  end

  it "reads backed enum cases only through ->value" do
    analyzer.value("Ver::V3->value", scope).should eq("v3")
    analyzer.value("Ver::LABEL", scope).should eq("label")
    analyzer.value("Ver::V3", scope).should be_nil
  end

  it "leaves anything outside the grammar unresolved" do
    analyzer.value("Paths::RUNTIME", scope).should be_nil
    analyzer.value("Paths::LOOP_A", scope).should be_nil
    analyzer.value("Paths::MISSING", scope).should be_nil
    analyzer.value("Unknown::BASE", scope).should be_nil
    analyzer.value("Paths::base()", scope).should be_nil
    analyzer.value("'a' . Unknown::X", scope).should be_nil
    analyzer.value("'a' . \"{$x}\"", scope).should be_nil
    analyzer.value("$prefix", scope).should be_nil
    analyzer.value("self::BASE", scope).should be_nil
  end

  it "reads a group prefix from the chain or the options array" do
    analyzer.group_prefix("Route::middleware('web')->prefix(Paths::BASE . '/mw')->group(", scope).should eq("v2/mw")
    analyzer.group_prefix("Route::group(['prefix' => P::BASE, 'as' => 'x.'], ", scope).should eq("v2")
    analyzer.group_prefix("Route::middleware('web')->group(", scope).should eq("")
    analyzer.group_prefix("Route::group(['prefix' => 'a' . Missing::X], ", scope).should be_nil
    analyzer.group_prefix("Route::prefix(Unknown::X)->group(", scope).should be_nil
  end

  it "keeps the last prefix call of a chain" do
    analyzer.group_prefix("Route::prefix(Paths::BASE)->prefix('second')->get(", scope).should eq("second")
    analyzer.group_prefix("Route::prefix('first')->prefix(Unknown::X)->get(", scope).should be_nil
  end

  it "reads inherited constants and stops at a supertype outside the app" do
    analyzer.value("Child::BASE", scope).should eq("v2")
    analyzer.value("Child::IV", scope).should eq("iv")
    analyzer.value("Child::TR", scope).should eq("tr")
    analyzer.value("Child::OWN", scope).should eq("own/v2")
    analyzer.value("VendorChild::IV", scope).should be_nil
    analyzer.value("Child::MISSING", scope).should be_nil
  end

  it "reads straight-line assignments in order" do
    content = "<?php\n$p = 'one';\nRoute::prefix($p)->group(A);\n$p = 'two';\nRoute::prefix($p)->group(B);\n"
    analyzer.var_at("p", content, "Route::prefix($p)->group(A)").should eq("one")
    analyzer.var_at("p", content, "Route::prefix($p)->group(B)").should eq("two")
    analyzer.var_at("p", "<?php\n$p = 'a';\n$p = $p . '/b';\nRoute::prefix($p);\n", "Route").should eq("a/b")
  end

  it "does not read a variable a branch, loop, reference or parameter writes" do
    analyzer.var_at("p", "<?php\n$p = 'a';\nif ($x) { $p = 'b'; }\nRoute::prefix($p);\n", "Route").should be_nil
    analyzer.var_at("p", "<?php\n$p = 'a';\nforeach ($xs as $x) { Route::prefix($p); $p = 'b'; }\n", "Route").should be_nil
    analyzer.var_at("p", "<?php\n$p = 'a';\n$q = &$p;\nRoute::prefix($p);\n", "Route").should be_nil
    analyzer.var_at("p", "<?php\n$p = 'a';\n$p .= 'b';\nRoute::prefix($p);\n", "Route").should be_nil
    analyzer.var_at("p", "<?php\n$x && $p = 'a';\nRoute::prefix($p);\n", "Route").should be_nil
    analyzer.var_at("p", "<?php\n$p = 'a';\nRoute::group(function ($p) { Route::prefix($p); });\n", "Route::prefix").should be_nil
  end

  it "reads a closure's own assignments and what it captures" do
    analyzer.var_at("p", "<?php\n$p = 'a';\nRoute::group(function () use ($p) { Route::prefix($p); });\n", "Route::prefix").should eq("a")
    analyzer.var_at("p", "<?php\n$p = 'a';\nRoute::group(fn () => Route::prefix($p));\n", "Route::prefix").should eq("a")
    analyzer.var_at("p", "<?php\n$p = 'a';\nRoute::group(function () { Route::prefix($p); });\n", "Route::prefix").should be_nil
    analyzer.var_at("p", "<?php\n$p = 'a';\nfunction f() { Route::prefix($p); }\n", "Route::prefix").should be_nil
    analyzer.var_at("l", "<?php\nRoute::group(function () { $l = 'loc'; Route::prefix($l); });\n", "Route::prefix").should eq("loc")
    analyzer.var_at("p", "<?php\n$p = 'a';\nRoute::group(function () use ($p) { $p = 'b'; Route::prefix($p); });\n", "Route::prefix").should eq("b")
  end

  after_all do
    FileUtils.rm_rf(root)
  end
end
