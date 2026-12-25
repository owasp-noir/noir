require "spec"
require "../../../src/miniparsers/php_calls"

describe Noir::PhpBlockParser do
  it "folds complete route strings while rejecting dynamic suffixes" do
    parser = Noir::PhpBlockParser.new(<<-PHP)
      <?php
      $app->get('/가' /* note */ . '/b' . "/c", $handler);
      $app->get('/users/' . $id, $handler);
      $app->get('/users/' . "$id", $handler);
      PHP
    parser.calls.map { |call| parser.route_literal(call.argument(0, "pattern")) }.should eq(["/가/b/c", nil, nil])
  end

  it "uses character spans for named arguments, nested calls and static closures" do
    parser = Noir::PhpBlockParser.new(<<-PHP)
      <div>$ignored->post('/example')</div>
      <?php
      // 한글 $fake->map(['GET'], '/wrong', 'fn');
      $app /* comment */ ->map(
        methods: ['GET', 'POST'], pattern: '/a,b',
        callable: static function ($req) use ($config) {
          return $req->getQueryParams()['sort'];
        }
      ); Route::get('/b', fn() => foo('x,y'));
      PHP
    parser.calls.map(&.name).should eq(%w[map getQueryParams get foo])
    call = parser.calls.first
    call.receiver.should eq("$app")
    parser.strings(call.argument(0, "methods")).should eq(%w[GET POST])
    parser.literal(call.argument(1, "pattern")).should eq("/a,b")
    parser.closure(call.argument(2, "callable")).try(&.kind.closure?).should be_true
    parser.key_after(parser.calls[1].stop).should eq("sort")
    parser.calls[2].receiver.should eq("Route")
    parser.closure(parser.calls[2].argument(1, "action")).try(&.kind.arrow_fn?).should be_true
  end

  it "separates named values from static members and rejects concatenations" do
    parser = Noir::PhpBlockParser.new(%q($app->get('/a' . '/b', Handler::class);), php_mode: true)
    parser.literal(parser.calls.first.argument(0, "pattern")).should be_nil
    parser.calls.first.args.last.name.should be_nil
  end
end

require "../../../src/miniparsers/php_route_extractor"

describe Noir::PhpRouteExtractor do
  it "tracks group spans even with nested closures and skips calls inside a handler" do
    extractor = Noir::PhpRouteExtractor.new(<<-PHP)
      <?php
      $api->group('/v1', function ($group) {
        $group->get(callable: function () { $cache->get('/hidden', 'fake'); }, pattern: '/health');
      }); $api->post('/', 'submit');
      PHP
    routes = extractor.routes(nil, %w[GET POST], 32)
    routes.map(&.path).should eq(["/health", "/"])
    routes.map(&.prefixes).should eq([["/v1"], [] of String])
    routes.map(&.line).should eq([3, 4])
  end
end

describe "PHP literal arrays and fluent calls" do
  it "keeps top-level options separate from nested metadata and comments" do
    parser = Noir::PhpBlockParser.new(<<-PHP)
      <?php
      // 'routes' => [['url' => '/ghost']]
      return array('routes' => array(['meta' => ['url' => 'wrong'], 'url' => '/articles']));
      PHP
    route = parser.entries(parser.keyed_array("routes")).first
    parser.fields(route.value).should eq({"url" => "/articles"})
  end

  it "tracks the outer chain past calls nested in named arguments" do
    parser = Noir::PhpBlockParser.new(<<-PHP)
      <?php Folio::domain('example')->path(path: resource_path('views/docs'))
          ->uri('/docs')->middleware(['*' => ['auth']]);
      PHP
    chain = parser.chain(parser.calls.first)
    chain.map(&.name).should eq(%w[domain path uri middleware])
    parser.call_at(chain[1].argument(0, "path")).try(&.name).should eq("resource_path")
  end
end

describe "PHP attribute arguments" do
  it "recognizes nested values and keeps class constants positional" do
    named, positional = Noir::PhpBlockParser.argument_values(%q(Foo::BAR, path: "/a,b", operations: [new Get(name: "a")]))
    named["path"].should eq(%q("/a,b"))
    named["operations"].should eq(%q([new Get(name: "a")]))
    positional.should eq(["Foo::BAR"])
  end

  it "supports Doctrine annotation syntax" do
    named, positional = Noir::PhpBlockParser.argument_values(%q("/path", methods={"GET", "POST"}), annotations: true)
    named["methods"].should eq(%q({"GET", "POST"}))
    positional.should eq([%q("/path")])
  end
end
