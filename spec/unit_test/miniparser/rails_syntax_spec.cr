require "spec"
require "../../../src/miniparsers/rails_route_syntax"
require "../../../src/miniparsers/rails_controller_syntax"

describe Noir::RailsRouteSyntax do
  it "isolates same-line registrations, nested scopes and wrapped arguments" do
    source = <<-RUBY
      Rails.application.routes.draw do
        namespace(:admin) { get('/one', to: 'a#one'); post '/two', to: 'a#two' }
        resources(
          :messages,
          only: %i[index show]
        )
      end
      RUBY
    stmts = Noir::RailsRouteSyntax.statements(source)
    stmts.map(&.directive).should eq(["", "namespace", "get", "post", "", "resources", ""])
    stmts[1].opens.should be_true
    stmts[4].closes.should be_true
    stmts[5].line.should eq(3)
    Noir::RailsRouteSyntax.options(stmts[5].args(stmts[5].text)).should eq({"only" => "index,show"})
  end
end

describe Noir::RailsControllerSyntax do
  it "distinguishes strong parameters, helper calls and local aliases in adjacent actions" do
    source = <<-RUBY
      class ItemsController
        BASE = %i[first last].freeze
        def create; input = params.require(:item); input.permit(*BASE, tags: []); end
        def show = fetch_record(params.dig(:data, :id))
        def fetch_record(key); render json: request.headers['X-Key']; end
        class Hidden
          def ignored; params[:wrong]; end
        end
      end
      RUBY
    result = Noir::RailsControllerSyntax.extract(source)
    result.json.should be_true
    result.actions.map(&.name).should eq(%w[create show fetch_record])
    result.actions.first.fields.should eq(%w[first last tags])
    result.actions[1].fields.should eq(["id"])
    result.actions.last.parameters.map(&.name).should eq(["X-Key"])
  end
end

describe Noir::RailsControllerSyntax do
  it "retains instance variable assignments and the leaf of a local dig read" do
    source = <<-RUBY
      class ItemsController
        def show
          @mode = params[:mode]
          @source = params.require(:ref)
          status = params.dig(:filter, :status)
        end
      end
      RUBY
    Noir::RailsControllerSyntax.extract(source).actions.first.fields.should eq(%w[mode ref status])
  end
end
