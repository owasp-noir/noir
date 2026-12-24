require "spec"
require "../../../src/miniparsers/hanami_route_extractor"
require "../../../src/miniparsers/hanami_action_extractor"

describe Noir::HanamiRouteExtractor do
  it "reads lexical prefixes and resource scopes independently of line layout" do
    source = <<-RUBY
      class Routes < Hanami::Routes
        define do
          namespace('v1') { get('/one', to: 'health.show'); post('/two', to: 'health.create') }
          slice :shop, at: '/' do
            resources(
              :cafes, only: [:show]
            ) { resources :reviews, only: %i[new create] }
          end
        end
      end
      RUBY
    routes = Noir::HanamiRouteExtractor.extract(source)
    routes.map { |route| {route.method, route.path} }.should eq([
      {"GET", "/v1/one"}, {"POST", "/v1/two"}, {"GET", "/cafes/:id"},
      {"GET", "/cafes/:cafe_id/reviews/new"}, {"POST", "/cafes/:cafe_id/reviews"},
    ])
    routes.last.target.should eq("cafes.reviews.create")
    routes.last.slice.should eq("shop")
  end
end

describe Noir::HanamiActionExtractor do
  it "reads nested declarations, real request reads and precise plugged handler bodies" do
    source = <<-RUBY
      class Show < Hanami::Action
        params do
          required(:filter).hash do
            required(:name).filled(:string)
          end
          optional :page
        end
        plug :authenticate
        def handle(request, response)
          request.params[:page]
          request.headers['X-Trace']
          hint = "request.cookies['quoted']"
        end
        private def authenticate(request, response) = Auth.check(request)
      end
      RUBY
    action = Noir::HanamiActionExtractor.extract(source)
    action.declared.should eq(["filter", "name", "page"])
    action.reads.map { |read| {read.name, read.type} }.should eq([{"page", "query"}, {"X-Trace", "header"}])
    action.bodies.map(&.line).should eq([10, 14])
    action.bodies.last.source.should eq("Auth.check(request)")
  end
end
