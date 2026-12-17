require "file_utils"
require "../../spec_helper"
require "../../../src/utils/http_symbols"
require "../../../src/analyzer/analyzers/php/lumen"

private def lumen_add_route_methods(source : String) : Array(String)
  dir = File.tempname("noir_lumen_add_route")
  path = File.join(dir, "routes", "web.php")
  Dir.mkdir_p(File.dirname(path))
  File.write(path, source)
  Analyzer::Php::Lumen.new(create_test_options).analyze_file(path)
    .map { |endpoint| "#{endpoint.method} #{endpoint.url}" }.sort!
ensure
  FileUtils.rm_rf(dir) if dir
end

describe Analyzer::Php::Lumen do
  it "reads scalar and array addRoute methods without non-HTTP duplicates" do
    lumen_add_route_methods(<<-PHP).should eq(["GET /multi", "GET /single", "POST /multi"])
      <?php
      $router->addRoute('get', '/single', 'Handler@show');
      $router->addRoute(['POST', 'GET', 'GET', 'CLI'], '/multi', 'Handler@index');
      PHP
  end
end
