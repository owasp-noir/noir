require "file_utils"
require "../../spec_helper"
require "../../../src/utils/http_symbols"
require "../../../src/analyzer/analyzers/php/codeigniter"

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

  it "keeps bare CI3 routes available to every HTTP method" do
    expected = ANY_ROUTE_HTTP_METHODS.map { |method| "#{method} /items" }.sort!
    codeigniter_methods("application/config/routes.php", <<-PHP).should eq(expected)
      <?php
      $route['items'] = 'items/index';
      PHP
  end
end
