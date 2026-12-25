require "spec"
require "../../../src/miniparsers/ruby_source_index"
require "../../../src/miniparsers/ruby_route_extractor"
require "../../../src/miniparsers/ruby_request_extractor"

describe Noir::RubySourceIndex do
  it "combines adjacent strings only when every part is static" do
    index = Noir::RubySourceIndex.parse(%q(get "/docs/" '한글'; post "/users/" "#{id}"))
    index.calls.select(&.name.in?("get", "post")).map(&.arguments.first.value).should eq(["/docs/한글", nil])
  end

  it "preserves lexical scopes and byte positions for wrapped and same-line calls" do
    source = <<-RUBY
      namespace('/한글') do
        get(
          '/one'
        ) { params[:first] }; post('/two') { params[:second] }
      end
      RUBY
    index = Noir::RubySourceIndex.parse(source)
    routes = index.calls.select(&.name.in?("get", "post"))
    routes.map(&.line).should eq([2, 4])
    routes.last.start_byte.should eq(source.byte_index("post"))
    routes.map(&.body).should eq(["params[:first]", "params[:second]"])
    routes.each { |call| index.calls[call.ancestors.first].name.should eq("namespace") }
  end

  it "bounds public instance methods by their class and Ruby visibility declarations" do
    source = <<-RUBY
      module Demo
        class ChatChannel < ApplicationCable::Channel
          def visible = :ok
          def self.singleton = :ok
          private def hidden = :ok
          def also_visible = :ok
          protected :also_visible
          private
          def helper
            if true
              :ok
            end
          end
          public
          def last = :ok
          class Nested
            def nested = :ok
          end
        end
      end
      RUBY
    index = Noir::RubySourceIndex.parse(source)
    type = index.types.first
    type.name.should eq("Demo::ChatChannel")
    type.superclass.should eq("ApplicationCable::Channel")
    type.methods.select { |method| method.visibility == "public" }.map(&.name).should eq(["visible", "last"])
    index.types.last.methods.map(&.name).should eq(["nested"])
  end
end

describe Noir::RubyRequestExtractor do
  it "reads executable request fields while keeping examples and response metadata out" do
    source = <<-RUBY
      params[:page]
      params.fetch(
        :cursor
      )
      request.env['HTTP_X_TRACE_ID']
      request.env['HTTP_VERSION']
      cookies['session_id']
      headers[:Accept]
      example = "params[:quoted]"
      text = <<~DOC
        params[:heredoc]
      DOC
      # params[:comment]
      RUBY
    actual = Noir::RubyRequestExtractor.extract(source).map { |param| {param.name, param.type} }
    actual.should contain({"page", "query"})
    actual.should contain({"cursor", "query"})
    actual.should contain({"X-Trace-Id", "header"})
    actual.should contain({"session_id", "cookie"})
    actual.should contain({"Accept", "header"})
    actual.size.should eq(5)
  end
end

describe Noir::RubyRouteExtractor do
  it "reads nested prefixes, multi-verb registrations and independent handler bodies" do
    source = <<-RUBY
      namespace('/api') do
        route %i[get post], '/things' do
          params.fetch(:page)
        end
        namespace('/v2') { get('/health') { 'ok' }; post('/done') { 'done' } }
      end
      RUBY
    routes = Noir::RubyRouteExtractor.extract(source)
    routes.map(&.path).should eq(["/things", "/health", "/done"])
    routes.first.methods.should eq(["GET", "POST"])
    routes.last.prefixes.should eq(["/api", "/v2"])
    routes.first.body.should eq("params.fetch(:page)")
  end

  it "ignores route examples, receiver calls and route-shaped handler code" do
    source = <<-RUBY
      hint = "get '/quoted' do end"
      # get '/comment' do end
      client.get('/outbound')
      get('/real') do
        get('/handler-helper')
        text = <<~DOC
          get '/heredoc' do end
        DOC
      end
      __END__
      get '/data' do end
      RUBY
    Noir::RubyRouteExtractor.extract(source).map(&.path).should eq(["/real"])
  end

  it "keeps regex captures and dynamic path placeholders" do
    source = <<-'RUBY'
      route :get, %r{\A/users/(?<slug>[^/]+)\z} do end
      get "/#{PREFIX}/things" do end
      RUBY
    Noir::RubyRouteExtractor.extract(source).map(&.path).should eq(["/users/:slug", "/{PREFIX}/things"])
  end
end

describe Noir::RubySourceIndex do
  it "tracks lexical nesting of relative and absolute qualified declarations" do
    index = Noir::RubySourceIndex.parse(<<-RUBY)
      module Shop
        class Types::Query < GraphQL::Schema::Object
          field(:items, [Item]) { argument(:page, Integer) }
          def helper; field(:hidden, String); end
        end
        class ::Types::Other; end
      end
      RUBY
    index.types.map(&.name).should eq(["Shop::Types::Query", "Types::Other"])
    index.calls.first.owner.should eq("Shop::Types::Query")
    index.calls.last.in_method.should be_true
  end
end
