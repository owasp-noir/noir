require "spec"
require "../../../src/miniparsers/joomla"

describe Noir::Joomla do
  it "ignores unregistered objects, comments, strings and interpolated paths" do
    source = <<-'PHP'
      <?php
      use Joomla\Router\Route;
      $unused = new Route(['GET'], 'v1/unused', 'test');
      // $router->createCRUDRoutes('v1/comment', 'test');
      $message = '$router->createCRUDRoutes("v1/text", "test")';
      $router->createCRUDRoutes("v1/$name", 'test');
      $router->addRoute(new Route(['POST'], 'v1/' . 'run', 'jobs.run'));
      PHP
    routes = Noir::Joomla.new(source).routes
    routes.map(&.path).should eq ["/api/index.php/v1/run"]
    routes.first.method.should eq "POST"
    routes.first.line.should eq 7
  end

  it "uses only the last route array registered in the same function" do
    source = <<-'PHP'
      <?php
      use Joomla\Router\Route as ApiRoute;
      function register($router) {
          $routes = [new ApiRoute(['GET'], 'v1/draft', 'draft')];
          $routes = [new ApiRoute(['GET'], 'v1/live', 'live')];
          $router->addRoutes($routes);
      }
      function other($router) {
          $router->addRoutes($routes);
      }
      PHP
    Noir::Joomla.new(source).routes.map(&.path).should eq ["/api/index.php/v1/live"]
  end

  it "limits constructor lookups to each registration after multibyte text" do
    source = <<-'PHP'
      <?php
      use Joomla\Router\Route;
      $name = '확인';
      $router->addRoutes([
          new Route(['GET'], 'a', 'a.get'),
          new \Joomla\Router\Route(['GET'], 'b', 'b.get')
      ]);
      $unregistered = new Route(['GET'], 'c', 'c.get');
      $router->addRoute(new Route(['GET'], 'd', 'd.get'));
      PHP
    Noir::Joomla.new(source).routes.map(&.path).should eq %w[/api/index.php/a /api/index.php/b /api/index.php/d]
  end
end
