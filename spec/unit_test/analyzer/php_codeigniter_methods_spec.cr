require "file_utils"
require "../../spec_helper"
require "../../../src/utils/http_symbols"
require "../../../src/analyzer/analyzers/php/codeigniter"

class CodeIgniterScanSpecHarness < Analyzer::Php::CodeIgniter
  def candidates : Array(String)
    scan_target_files
  end
end

private def codeigniter_methods(relative : String, source : String) : Array(String)
  dir = File.tempname("noir_codeigniter_methods")
  path = File.join(dir, relative)
  Dir.mkdir_p(File.dirname(path))
  File.write(path, source)
  Analyzer::Php::CodeIgniter.new(create_test_options).analyze_file(path)
    .map { |endpoint| "#{endpoint.method} #{endpoint.url}" }.sort!
ensure
  FileUtils.rm_rf(dir) if dir
end

describe Analyzer::Php::CodeIgniter do
  it "scans only conventional route files" do
    locator = CodeLocator.instance
    locator.clear_all

    ci3 = "/repo/application/config/routes.php"
    ci4 = "/repo/app/Config/Routes.php"
    locator.register_file(ci4, "<?php")
    locator.register_file(ci3, "<?php")
    locator.register_file("/repo/src/Routes.php", "<?php")
    locator.register_file("/repo/app/config/routes.php", "<?php")

    CodeIgniterScanSpecHarness.new(create_test_options).candidates.should eq([ci3, ci4].sort!)
  ensure
    CodeLocator.instance.clear_all
  end

  it "emits only HTTP methods from CI4 match arrays" do
    codeigniter_methods("app/Config/Routes.php", <<-PHP).should eq(["GET /items", "POST /items"])
      <?php
      $routes->match(['get', 'cli', 'post', 'custom', 'get'], 'items', 'Items::index');
      PHP
  end

  it "skips CLI and non-method qualifiers in CI3 routes" do
    codeigniter_methods("application/config/routes.php", <<-PHP).should eq(["GET /items", "POST /items"])
      <?php
      $route['items']['get'] = 'items/index';
      $route['items']['post'] = 'items/create';
      $route['items']['cli'] = 'items/task';
      $route['items']['namespace'] = 'items/other';
      PHP
  end

  it "skips reserved CI3 route configuration entries" do
    codeigniter_methods("application/config/routes.php", <<-PHP).should eq(["GET /items"])
      <?php
      $route['default_controller'] = 'welcome/index';
      $route['404_override'] = 'errors/not_found';
      $route['translate_uri_dashes'] = TRUE;
      $route['items']['get'] = 'items/index';
      PHP
  end

  it "keeps bare CI3 routes available to every HTTP method" do
    expected = ANY_ROUTE_HTTP_METHODS.map { |method| "#{method} /items" }.sort!
    codeigniter_methods("application/config/routes.php", <<-PHP).should eq(expected)
      <?php
      $route['items'] = 'items/index';
      PHP
  end
end
