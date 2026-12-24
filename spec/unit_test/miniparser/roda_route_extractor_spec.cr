require "spec"
require "../../../src/miniparsers/roda_route_extractor"

describe Noir::RodaRouteExtractor do
  it "binds wrapped matchers to the route receiver and isolates sibling blocks" do
    source = <<-RUBY
      route do |request|
        request.on(
          'items', Integer
        ) do |id|
          request.get('view') { request.params[:page] }; request.post { 'ok' }
          r.get('unrelated')
        end
        request.get('history', [Integer, true]) { |year| 'ok' }
      end
      RUBY
    routes = Noir::RodaRouteExtractor.extract(source)
    routes.map(&.path).should eq(["/items/{id}/view", "/items/{id}", "/history", "/history/{year}"])
    routes.map(&.params).should eq([["id"], ["id"], [] of String, ["year"]])
    routes[1].handler.body.should eq("'ok'")
  end
end
