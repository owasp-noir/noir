require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/cakephp"

class CakePHPScanSpecHarness < Analyzer::Php::CakePHP
  def candidates : Array(String)
    scan_target_files
  end
end

private def cake_routes_in(content : String) : Array(Endpoint)
  root = File.tempname("cakephp_hyperf_literal")
  path = File.join(root, "config", "routes.php")
  Dir.mkdir_p(File.dirname(path))
  File.write(path, content)
  Analyzer::Php::CakePHP.new(create_test_options).analyze_file(path)
ensure
  File.delete(path) if path && File.exists?(path)
  Dir.delete(File.dirname(path)) if path && Dir.exists?(File.dirname(path))
  Dir.delete(root) if root && Dir.exists?(root)
end

describe Analyzer::Php::CakePHP do
  it "scans only PHP route config files" do
    locator = CodeLocator.instance
    locator.clear_all
    route_config = "/repo/config/routes.php"
    locator.register_file(route_config, "<?php")
    locator.register_file("/repo/src/Controller/routes.php", "<?php")
    locator.register_file("/repo/config/routes.php.twig", "<?php")

    CakePHPScanSpecHarness.new(create_test_options).candidates.should eq([route_config])
  ensure
    CodeLocator.instance.clear_all
  end

  it "keeps CakePHP routes when a string mentions Hyperf" do
    found = cake_routes_in(<<-'PHP')
      <?php
      use Cake\Routing\RouteBuilder;
      $note = 'Hyperf\HttpServer\Router\Router is not used here';
      $routes->get('/cake', ['controller' => 'Pages', 'action' => 'display']);
      PHP

    found.map { |endpoint| {endpoint.method, endpoint.url} }.should contain({"GET", "/cake"})
  end

  it "ignores a fully qualified Hyperf router in the same routes file" do
    found = cake_routes_in(<<-'PHP')
      <?php
      \Hyperf\HttpServer\Router\Router::get('/hyperf', [Handler::class, 'show']);
      PHP

    found.should be_empty
  end
end
