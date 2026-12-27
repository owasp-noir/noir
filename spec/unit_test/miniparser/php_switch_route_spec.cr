require "spec"
require "../../../src/miniparsers/php_switch_route_extractor"

private def switch_verbs(source : String)
  extractor = Noir::PhpSwitchRouteExtractor.new("<?php\n" + source)
  switches = extractor.route_switches
  handlers = extractor.handler_code
  result = {} of String => Array(String)
  switches.each do |dispatch|
    dispatch.routes.each do |route|
      verbs = extractor.case_methods(handlers[route.body].join, route.body.begin, dispatch.bindings)
      route.labels.each { |path, _| result[path] = verbs }
    end
  end
  result
end

describe Noir::PhpSwitchRouteExtractor do
  it "resolves complete path expressions and static labels without accepting dynamic suffixes" do
    routes = switch_verbs(<<-'PHP')
      $uri = ($_SERVER['REQUEST_URI'] ?? '/');
      $path = \PARSE_URL(component: \PHP_URL_PATH, url: $uri);
      switch (rawurldecode(($path))) {
        case '/a' /* comment */ . '/b': break;
        case '/price$usd': break;
        case "/it's": break;
        case "/users/$id": break;
        case '/prefix' . $dynamic: break;
      }
      $copy = $path;
      switch ($copy) { case '/too-many-hops': break; }
      switch (parse_url($uri, PHP_URL_QUERY)) { case '/query': break; }
      switch (App\trim($uri)) { case '/custom': break; }
      PHP
    routes.keys.should eq(["/a/b", "/price$usd", "/it's"])
  end

  it "keeps snapshots separate across functions and successive switches" do
    routes = switch_verbs(<<-PHP)
      function unrelated() { $m = $_SERVER['REQUEST_METHOD']; }
      switch ($_SERVER['PATH_INFO']) { case '/before': if ($m == 'PUT') {} break; }
      $m = $_SERVER['REQUEST_METHOD'];
      switch ($_SERVER['PATH_INFO']) { case '/during': if ($m == 'PUT') {} break; }
      $m = 'action';
      switch ($_SERVER['PATH_INFO']) { case '/after': if ($m == 'PUT') {} break; }
      PHP
    routes.should eq({"/before" => [] of String, "/during" => ["PUT"], "/after" => [] of String})
  end

  it "respects local aliases, overwrites, unset and fall-through" do
    routes = switch_verbs(<<-'PHP')
      $m = \STRTOUPPER($_SERVER['REQUEST_METHOD']);
      switch ($_SERVER['PATH_INFO']) {
        case '/first': $local = $m;
        case '/second': if ('delete' === strtolower($local)) {} break;
        case '/overwrite': $m = 'command'; if ($m === 'PUT') {} break;
        case '/unset': unset($m); if ($m == 'POST') {} break;
        case '/intact': if (($m) === 'HEAD') {} break;
      }
      PHP
    routes["/first"].should eq(["DELETE"])
    routes["/second"].should be_empty
    routes["/overwrite"].should be_empty
    routes["/unset"].should be_empty
    routes["/intact"].should eq(["HEAD"])
  end

  it "does not bind members, booleans or transformed values to the request method" do
    routes = switch_verbs(<<-PHP)
      Config::$m = $_SERVER['REQUEST_METHOD'];
      $bool = $_SERVER['REQUEST_METHOD'] === 'GET';
      $key = $_SERVER['REQUEST_METHOD'] . '/';
      switch ($_SERVER['PATH_INFO']) {
        case '/ignored':
          if ($m === 'TRACE' || $bool === 'POST' || $key === 'PUT') {}
      }
      PHP
    routes["/ignored"].should be_empty
  end

  it "only uses positive tests of the request method within the handler scope" do
    routes = switch_verbs(<<-PHP)
      $m = $_SERVER['REQUEST_METHOD'];
      switch ($_SERVER['PATH_INFO']) {
        case '/guard':function unused() { if ($_SERVER['REQUEST_METHOD'] == 'QUERY') {} }
          if (!($m === 'DELETE') || $m !== 'PUT' || !(in_array($m, ['POST']))) {}
          if (custom($m) === 'CONNECT' || $m === 'TRACE' . $suffix) {}
          if ($obj->$m === 'PATCH' || App\\in_array($m, ['GET']) || $obj->in_array($m, ['POST'])) {}
          if ('HEAD' === $m) {}
      }
      PHP
    routes["/guard"].should eq(["HEAD"])
  end

  it "reads only top-level literal array values, in order and once per method" do
    routes = switch_verbs(<<-PHP)
      $m = trim(string: $_SERVER['REQUEST_METHOD']);
      switch ($_SERVER['PATH_INFO']) {
        case '/array':
          if (\\IN_ARRAY(haystack: ARRAY('GET' => 'POST', ['PUT'], f('DELETE'), 'PATCH', 'POST', 'XYZ'), needle: $m)) {}
      }
      PHP
    routes["/array"].should eq(["POST", "PATCH"])
  end
end
