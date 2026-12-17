require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/cakephp"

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
