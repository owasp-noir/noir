require "../../spec_helper"
require "../../../src/miniparsers/flight_route_extractor"

private def flight_routes(code : String) : Array(String)
  Noir::FlightRouteExtractor.new("<?php\n#{code}").routes(32).map do |route|
    "#{route.methods.empty? ? "*" : route.methods.join("|")} #{route.pattern}"
  end
end

describe Noir::FlightRouteExtractor do
  it "tells the facade's methods from the router's" do
    flight_routes(<<-PHP).should eq(["* /a", "GET /b", "GET /c", "POST /d", "GET /e"])
      Flight::route('/a', 'handler');
      Flight::get('/facade', 'default');
      Flight::map('/facade', 'handler');
      Flight::router()->get('/b', 'handler');
      Flight::app()->router()->get('/c', 'handler');
      Flight::app()->post('/d', 'handler');
      $this->router->get('/e', $handler);
      PHP
  end

  it "wants a handler from a variable with another name" do
    flight_routes(<<-PHP).should eq(["POST /a", "POST /b", "POST /c"])
      $r->post('/a', function () {});
      $r->post('/b', [Home::class, 'index']);
      $r->post('/c', $this->store(...));
      $client->post('/x', ['amount' => 1]);
      $client->post('/y', $payload);
      $client->get('/z');
      PHP
  end

  it "joins group prefixes by concatenation and leaves a group at its end" do
    flight_routes(<<-PHP).should eq(["GET /api/a", "GET /api/v2/b", "GET /api", "GET /c"])
      Flight::group('/api', function () {
          Flight::route('GET /a', 'f');
          Flight::group('/v2', function () { Flight::route('GET /b', 'f'); }, [Auth::class]);
          Flight::route('GET ', 'f');
      });
      Flight::route('GET /c', 'f');
      PHP
  end

  it "maps a resource, `only` winning over `except`" do
    flight_routes("Flight::resource('/p', P::class);").should eq([
      "GET /p", "GET /p/create", "POST /p", "GET /p/@id", "GET /p/@id/edit", "PUT /p/@id", "DELETE /p/@id",
    ])
    flight_routes("$router->mapResource('/p', P::class, ['only' => ['show'], 'except' => ['show']]);").should eq(["GET /p/@id"])
    flight_routes("$app->resource('/p', P::class, ['except' => ['index', 'create', 'store', 'edit', 'update']]);").should eq(["GET /p/@id", "DELETE /p/@id"])
  end

  it "stops at the group depth limit" do
    extractor = Noir::FlightRouteExtractor.new(<<-PHP)
      <?php
      Flight::group('/a', function () {
          Flight::group('/b', function () { Flight::route('/deep', 'f'); });
          Flight::route('/c', 'f');
      });
      PHP
    extractor.routes(1).map(&.pattern).should eq(["/a/c"])
    extractor.truncated?.should be_true
  end

  it "expands optional parts and keeps regex syntax" do
    expand = ->(pattern : String) { Noir::FlightRouteExtractor.expand(pattern) }
    expand.call("/blog(/@y(/@m:[0-9]{2}))").urls.should eq(["/blog", "/blog/{y}", "/blog/{y}/{m:[0-9]{2}}"])
    expand.call("/a(/@b)(/@c)").urls.should eq(["/a", "/a/{c}", "/a/{b}", "/a/{b}/{c}"])
    expand.call("//a//").urls.should eq(["/a"])
    expand.call("*").urls.should eq(["/*"])
    expand.call("/u/[0-9]+").should eq(Noir::FlightRouteExtractor::Expansion.new(["/u/[0-9]+"], true))
    expand.call("/(en|fr)/@id").regex.should be_true
    expand.call("/a" + "(/@b)" * 40).urls.size.should be <= Noir::FlightRouteExtractor::MAX_VARIANTS
  end
end
