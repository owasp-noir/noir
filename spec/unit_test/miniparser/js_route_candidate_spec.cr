require "../../spec_helper"
require "../../../src/miniparsers/js_route_extractor"

describe Noir::JSRouteExtractor do
  describe ".route_call_candidate?" do
    it "includes event-shaped on calls only for consumers that read them as routes" do
      source = "events.on('ready', start);"

      Noir::JSRouteExtractor.route_call_candidate?(source).should be_false
      Noir::JSRouteExtractor.route_call_candidate?(source, on_routes: true).should be_true
    end

    it "keeps ordinary HTTP route calls in the shared candidate set" do
      Noir::JSRouteExtractor.route_call_candidate?("app.get('/health', handler)").should be_true
    end

    it "recognizes bracket, typed and registration call shapes" do
      [
        "app['get']('/health', handler)",
        "app.get<{ Query: Params }>('/health', handler)",
        "fastify.register(plugin)",
      ].each do |source|
        Noir::JSRouteExtractor.route_call_candidate?(source).should be_true
      end
    end
  end
end
