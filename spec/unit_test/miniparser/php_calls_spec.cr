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

  it "ignores declarations returning by reference and keeps the call" do
    parser = Noir::PhpBlockParser.new(<<-PHP)
      <?php
      FUNCTION &sample() {}
      class Factory { public function /* comment */ & /* comment */ build() {} }
      sample();
      PHP
    parser.calls.map(&.name).should eq(["sample"])
    parser.calls.first.start.should eq(parser.lexer.masked.join.rindex!("sample"))
  end

  it "distinguishes grouping after language constructs from calls" do
    parser = Noir::PhpBlockParser.new(<<-PHP)
      <?php
      function g() { yield (value()); return (result()); }
      echo (first()); print (second()); include (path()); REQUIRE_ONCE (fileName());
      $obj->print(); $echo(); Example::yield();
      PHP
    parser.calls.map(&.name).should eq(%w[value result first second path fileName print echo yield])
  end

  it "keeps nullsafe links and stops at an unrelated receiver" do
    parser = Noir::PhpBlockParser.new(<<-PHP)
      <?php $a?->first() /* note */ ?->next()->last(); $b->other();
      PHP
    first = parser.calls.first
    first.receiver.should eq("$a")
    first.operator.should eq("?->")
    parser.chain(first).map(&.name).should eq(%w[first next last])
  end

  it "only binds local assignments, including explicitly global calls" do
    parser = Noir::PhpBlockParser.new(<<-'PHP')
      <?php $$x = foo(); $obj->$x = foo(); X:: /* note */ $x = foo(); $x = \foo();
      PHP
    parser.calls.map { |call| parser.binding(call) }.should eq([nil, nil, nil, "x"])
  end

  it "keeps opaque values and named arrow functions intact between comments" do
    src = "<?php f(/* before */ `x,y)` /* after */, \"{$a[\")\"]}\", cb: fn($x) => g($x), '끝');"
    parser = Noir::PhpBlockParser.new(src)
    call = parser.calls.first
    parser.calls.map(&.name).should eq(%w[f g])
    call.args.map { |arg| parser.text(arg.value) }.should eq([
      "`x,y)`", "\"{$a[\")\"]}\"", "fn($x) => g($x)", "'끝'",
    ])
    call.args[2].name.should eq("cb")
    parser.literal(call.args.first.value).should be_nil
    parser.literal(call.args.last.value).should eq("끝")
  end

  it "looks up attributed callback arguments without confusing nested callbacks" do
    parser = Noir::PhpBlockParser.new(<<-PHP)
      <?php
      wrap(#[A('x,y')] static function() { return fn() => 2; },
           other(), cb: #[B] fn() => 'value');
      PHP
    call = parser.calls.first
    parser.closure(call.args.first.value).try(&.kind.closure?).should be_true
    parser.closure(call.args[1].value).should be_nil
    parser.closure(call.argument(2, "cb")).try(&.kind.arrow_fn?).should be_true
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

describe "PHP call boundary regressions" do
  it "rejects builtin-shaped constructors while keeping global function calls" do
    parser = Noir::PhpBlockParser.new(%q(new file_get_contents('php://input'); new \json_decode($x); \file_get_contents('php://input');), php_mode: true)
    parser.calls.map { |call| !!parser.function_start(call) }.should eq([false, false, true])
  end
end

describe "PHP call boundary regressions" do
  it "does not treat first-class callable syntax as a builtin invocation" do
    parser = Noir::PhpBlockParser.new(%q($reader = file_get_contents(...); file_get_contents(...$args);), php_mode: true)
    parser.calls.map { |call| !!parser.function_start(call) }.should eq([false, true])
  end
end

describe "PHP call boundary regressions" do
  it "keeps explicit named values after unpacking and refuses guessed positions" do
    parser = Noir::PhpBlockParser.new(%q(f(...$args, pattern: '/fixed')), php_mode: true)
    call = parser.calls.first
    call.argument(0, "key").should be_nil
    call.argument(1, "other").should be_nil
    parser.literal(call.argument(0, "pattern")).should eq("/fixed")
  end
end

describe "PHP call boundary regressions" do
  it "does not use a closure that is only the prefix of another expression" do
    parser = Noir::PhpBlockParser.new(%q(f(function () {} . '/suffix', function () {} /* end */)), php_mode: true)
    call = parser.calls.first
    parser.closure(call.args.first.value).should be_nil
    parser.closure(call.args.last.value).should_not be_nil
  end
end

describe "PHP call boundary regressions" do
  it "does not read ordinary grouping as an array" do
    parser = Noir::PhpBlockParser.new(%q(f((resolve()), array('yes'), ['ok'])), php_mode: true)
    call = parser.calls.first
    parser.array_body(call.args.first.value).should be_nil
    parser.entries(call.args.first.value).should be_empty
    parser.strings(call.args[1].value).should eq(["yes"])
    parser.strings(call.args[2].value).should eq(["ok"])
  end
end

describe "PHP call boundary regressions" do
  it "reads arrays inside grouping without accepting array casts" do
    parser = Noir::PhpBlockParser.new(%q(f((['GET']), ((array('POST'))), (array) $dynamic)), php_mode: true)
    parser.calls.first.args.map { |arg| parser.strings(arg.value) }.should eq([["GET"], ["POST"], [] of String])
  end
end

describe "PHP call boundary regressions" do
  it "keeps PHP's last value for duplicate literal array keys" do
    parser = Noir::PhpBlockParser.new(%q(['url' => '/old', 'url' => '/new']), php_mode: true)
    parser.fields(0...parser.lexer.masked.size).should eq({"url" => "/new"})
  end
end

describe "PHP call boundary regressions" do
  it "drops a literal value overwritten by a dynamic expression" do
    parser = Noir::PhpBlockParser.new(%q(['url' => '/stale', 'url' => $dynamic, 'verb' => 'POST']), php_mode: true)
    parser.fields(0...parser.lexer.masked.size).should eq({"verb" => "POST"})
  end
end

describe "PHP call boundary regressions" do
  it "keeps only fields established after an unknown key or spread" do
    parser = Noir::PhpBlockParser.new(%q(f(['url' => '/stale', ...$options, 'verb' => 'GET'], ['url' => '/old', $key => '/unknown', 'url' => '/sure'])), php_mode: true)
    call = parser.calls.first
    parser.fields(call.args[0].value).should eq({"verb" => "GET"})
    parser.fields(call.args[1].value).should eq({"url" => "/sure"})
  end
end

describe "PHP call boundary regressions" do
  it "does not mistake a static or nested property for a local router" do
    parser = Noir::PhpBlockParser.new(%q(Config::$app->get('/x'); $container->app->post('/y'); $this->request->get('q');), php_mode: true)
    parser.calls.map(&.receiver).should eq(["Config::$app", "$container->app", "$this->request"])
  end
end

describe "PHP input expression regressions" do
  it "does not raise for a missing value at the end of a configuration array" do
    parser = Noir::PhpBlockParser.new(%q(['url' => ]), php_mode: true)
    parser.fields(0...parser.lexer.masked.size).should be_empty
    parser.static_literal(parser.lexer.masked.size...parser.lexer.masked.size).should be_nil
  end
end

describe "PHP complete receiver trivia" do
  it "canonicalizes comments and spacing within property receivers" do
    parser = Noir::PhpBlockParser.new(%q(\Yii /* framework */ :: $app -> request /* accessor */ -> get('page')), php_mode: true)
    parser.calls.first.receiver.should eq("\\Yii::$app->request")
  end
end

describe "PHP call-result subscript reads" do
  it "ignores writes while keeping updates, comparisons and object dereferences" do
    parser = Noir::PhpBlockParser.new(%q(f()['local'] = 1; g()['counter'] += 1; h()['parent']['child'] = 1; j()['object']->value = 1; k()['id'] === 1;), php_mode: true)
    parser.calls.map { |call| parser.key_after(call.stop) }.should eq([nil, "counter", nil, "object", "id"])
  end
end
