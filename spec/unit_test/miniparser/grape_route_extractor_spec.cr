require "spec"
require "../../../src/miniparsers/grape_route_extractor"

describe Noir::GrapeRouteExtractor do
  it "binds declarations and loop variables to lexical route blocks" do
    source = <<-'RUBY'
      class Service < Grape::API
        prefix :api
        { "person" => 1, "group" => 2 }.each do |kind, count|
          resource kind.pluralize do
            params { requires(:title) }
            route(%i[get patch], "by/#{kind}") { params[:title] }; get(:other) {}
          end
        end
      end
      RUBY
    entries = Noir::GrapeRouteExtractor.extract(Noir::RubySourceIndex.parse(source))
    entries.map(&.prefixes.last).should eq(%w[people groups people groups])
    entries.first.methods.should eq(%w[GET PATCH])
    entries.first.paths.should eq(["by/person"])
    entries.first.declared.should eq(["title"])
    entries.last.declared.should be_empty
  end
end
