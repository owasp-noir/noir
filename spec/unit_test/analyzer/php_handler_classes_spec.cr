require "file_utils"
require "../../spec_helper"
require "../../../src/models/code_locator"
require "../../../src/analyzer/analyzers/php/flight"

private def flight_controller_params(files : Hash(String, String), route_file : String) : Hash(String, Array(String))
  dir = File.tempname("noir_handler_classes")
  locator = CodeLocator.instance
  locator.clear_all
  files.each do |name, content|
    path = File.join(dir, name)
    Dir.mkdir_p(File.dirname(path))
    File.write(path, content)
    locator.register_file(path, content)
  end
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(dir)])
  Analyzer::Php::Flight.new(options).analyze_file(File.join(dir, route_file)).to_h { |e| {e.url, e.params.map(&.name)} }
ensure
  CodeLocator.instance.clear_all
  FileUtils.rm_rf(dir) if dir
end

private def controller(key : String) : String
  "<?php\nnamespace App;\nclass Home { public function __invoke() { Flight::request()->query['#{key}']; } }\n"
end

describe Analyzer::Php::HandlerClasses do
  routes = "<?php\nFlight::route('GET /x', \\App\\Home::class);\n"

  it "reads the class of the route's own app in a monorepo" do
    files = {
      "a/composer.json" => "{}", "a/routes.php" => routes, "a/src/Home.php" => controller("from_a"),
      "b/composer.json" => "{}", "b/routes.php" => routes, "b/src/Home.php" => controller("from_b"),
    }
    flight_controller_params(files, "a/routes.php").should eq({"/x" => ["from_a"]})
    flight_controller_params(files, "b/routes.php").should eq({"/x" => ["from_b"]})
  end

  it "keeps PSR-4 cache hits and misses independent of lookup order" do
    exact = "Flight::route('GET /exact', \\App\\Home::class);"
    other = "Flight::route('GET /other', \\App\\home::class);"
    [[exact, other], [other, exact]].each do |calls|
      files = {"src/Home.php" => controller("q"), "routes.php" => "<?php\n" + calls.join("\n")}
      flight_controller_params(files, "routes.php").should eq({"/exact" => ["q"], "/other" => [] of String})
    end
  end

  it "binds self to the declaring class and static to the called class" do
    source = <<-PHP
      <?php
      class Base {
          public function early() { self::helper(); }
          public function late() { static::helper(); }
          protected static function helper() { Flight::request()->query['base']; }
      }
      class Home extends Base {
          protected static function helper() { Flight::request()->query['home']; }
      }
      Flight::route('GET /early', [Home::class, 'early']);
      Flight::route('GET /late', [Home::class, 'late']);
      PHP
    flight_controller_params({"index.php" => source}, "index.php").should eq({"/early" => ["base"], "/late" => ["home"]})
  end

  it "does not choose between classes of other apps" do
    files = {
      "a/composer.json" => "{}", "a/routes.php" => routes,
      "b/composer.json" => "{}", "b/src/Home.php" => controller("from_b"),
      "c/composer.json" => "{}", "c/src/Home.php" => controller("from_c"),
    }
    flight_controller_params(files, "a/routes.php").should eq({"/x" => [] of String})
  end

  it "reads a class of the route file and ends on a cyclic hierarchy" do
    flight_controller_params({"index.php" => <<-PHP}, "index.php").should eq({"/x" => ["q"], "/y" => [] of String})
      <?php
      class Home { function __invoke() { Flight::request()->query['q']; $this->__invoke(); } }
      class A extends B {}
      class B extends A {}
      Flight::route('GET /x', Home::class);
      Flight::route('GET /y', A::class);
      PHP
  end
end
