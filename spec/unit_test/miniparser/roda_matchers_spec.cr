require "spec"
require "../../../src/miniparsers/roda_route_extractor"

private def roda_paths(body : String)
  Noir::RodaRouteExtractor.extract("route do |r|\n#{body}\nend").map(&.path)
end

describe Noir::RodaRouteExtractor do
  it "expands literal alternatives in both branches and leaves" do
    roda_paths("r.on ['a', 'b'] do; r.get ['show', 'view'] do end; end").should eq(%w[/a/show /a/view /b/show /b/view])
  end

  it "supports word arrays and skips interpolated words" do
    roda_paths(%q(r.get %W[one #{other} two] do end)).should eq(%w[/one /two])
  end

  it "counts array string captures before typed captures" do
    roda_paths("r.get %w[users groups], Integer do |kind, id| end").should eq(%w[/users/{id} /groups/{id}])
  end

  it "tracks capture positions separately for an omitted matcher" do
    roda_paths("r.get ['v1', true], String do |first, second| end").should eq(%w[/{first} /v1/{second}])
  end

  it "combines independent optional segments without losing intermediate paths" do
    roda_paths("r.get ['a', true], ['b', true] do end").sort.should eq(%w[/ /a /a/b /b])
  end

  it "stops an alternatives list at unconditional true" do
    roda_paths("r.get 'ok', [true, 'unreachable'] do end").should eq(["/ok"])
  end

  it "rejects false and nil matchers on leaves and ancestors" do
    roda_paths("r.get false do end; r.on nil do; r.post 'bad' do end; end").should be_empty
  end

  it "rejects empty alternatives but retains valid siblings" do
    roda_paths("r.get [] do end; r.get 'ok' do end").should eq(["/ok"])
  end

  it "deduplicates alternatives in declaration order" do
    roda_paths("r.get ['x', 'y', 'x', false, nil] do end").should eq(%w[/x /y])
  end

  it "keeps known alternatives without inventing a shorter dynamic path" do
    roda_paths("r.get 'items', dynamic do end; r.get [dynamic, 'ok'] do end").should eq(["/ok"])
  end

  it "decodes quoted symbols as named captures" do
    roda_paths(%q(r.get :"\x69d" do end)).should eq(["/{id}"])
  end

  it "retains typed segments even if the handler ignores the yield" do
    roda_paths("r.get 'items', Integer, String do end").should eq(["/items/{param1}/{param2}"])
  end

  it "preserves interpolated segments and escaped markers" do
    roda_paths(%q(r.get "v#{version}/\#{fixed}" do end)).should eq([%q(/v{version}/#{fixed})])
  end

  it "recognizes explicitly qualified Roda route blocks" do
    Noir::RodaRouteExtractor.extract("::Roda.route { |req| req.get('ok') {} }").map(&.path).should eq(["/ok"])
  end

  it "supports the request helper in a parameterless route block" do
    Noir::RodaRouteExtractor.extract("route { request.get('ok') {} }").map(&.path).should eq(["/ok"])
  end

  it "does not turn blockless calls into routes" do
    roda_paths("r.get('outbound'); r.post; r.root").should be_empty
  end

  it "ignores calls on a request shadowed by a nested block" do
    roda_paths("rows.each { |r| r.get('fake') {} }; r.get('live') {}").should eq(["/live"])
  end

  it "does not mistake a path capture for the outer request" do
    roda_paths("r.on Integer do |r|; r.get 'fake' do end; end").should be_empty
  end

  it "isolates nested methods and classes" do
    roda_paths("def helper; r.get('fake') {}; end; class Other; r.post('also_fake') {}; end").should be_empty
  end

  it "rejects route-like blocks on unrelated receivers" do
    Noir::RodaRouteExtractor.extract("client.route { |r| r.get('fake') {} }").should be_empty
  end

  it "does not append a path to a terminal is matcher" do
    roda_paths("r.is 'foo' do; r.get 'bad' do end; r.post do end; end").should eq(["/foo"])
  end

  it "respects nested HTTP method constraints without leaking to siblings" do
    source = <<-RUBY
      route do |r|
        r.on 'api', method: [:get, 'POST'] do
          r.get 'read' do end
          r.put 'bad' do end
          r.on({:method => :post}) do
            r.get 'bad' do end
            r.post 'write' do end
          end
        end
        r.put 'live' do end
      end
      RUBY
    Noir::RodaRouteExtractor.extract(source).map(&.path).should eq(%w[/api/read /api/write /live])
  end

  it "honors constraints on individual verbs and root" do
    roda_paths("r.post 'bad', method: :get do end; r.on method: :post do; r.root do end; end").should be_empty
  end

  it "recognizes additional all_verbs handlers" do
    source = "route { |r| r.trace('t') {}; r.link('l') {}; r.unlink('u') {} }"
    Noir::RodaRouteExtractor.extract(source).map(&.method).should eq(%w[TRACE LINK UNLINK])
  end

  it "does not discard a possible method from a partially dynamic constraint" do
    roda_paths("r.on method: [:post, dynamic] do; r.get('ok') {}; end").should eq(["/ok"])
  end

  it "matches no verb for an empty method list" do
    roda_paths("r.on method: [] do; r.get('bad') {}; end").should be_empty
  end

  it "does not spend the variant limit on duplicates" do
    args = Array.new(300, "'same'").join(", ")
    roda_paths("r.get([#{args}, 'last']) {}").should eq(%w[/same /last])
  end

  it "bounds the product per handler and still emits later routes" do
    args = Array.new(18) { "['a', 'b']" }.join(", ")
    paths = roda_paths("r.get(#{args}) {}; r.get('last') {}")
    paths.last.should eq("/last")
    paths.size.should eq(257)
    paths.uniq.should eq(paths)
  end
end

private def roda_fields(source : String)
  Noir::RodaRouteExtractor.extract(source).map do |route|
    Noir::RodaRouteExtractor.parameters(route).map { |field| {field.name, field.type} }
  end
end

describe "Roda handler inputs" do
  it "maps Rack query and form collections on the actual request receiver" do
    source = "route { |req| req.post('save') { req.GET[:q]; req.POST.fetch(:title); other.POST[:ignore] } }"
    roda_fields(source).first.should eq([{"q", "query"}, {"title", "form"}])
  end

  it "normalizes Rack headers, excluding transport metadata" do
    source = "route { |req| req.get { req.env['HTTP_X_TOKEN']; req.env['HTTP_VERSION']; req.env['PATH_INFO'] } }"
    roda_fields(source).first.should eq([{"X-Token", "header"}])
  end

  it "tracks JSON and form aliases but ignores unrelated payloads" do
    source = <<-RUBY
      route do |req|
        req.post 'save' do
          doc = JSON.parse(req.body.read)
          doc[:name]
          Rack::Utils.parse_query(req.body.read)[:form_key]
          JSON.parse(other.body.read)[:fake]
        end
      end
      RUBY
    roda_fields(source).first.should eq([{"name", "json"}, {"form_key", "form"}])
  end

  it "distinguishes identical handlers with and without outer parameter shadowing" do
    source = <<-RUBY
      route do |r|
        r.on Integer do |params|
          r.get { params[:q]; r.cookies[:session] }
        end
        r.get { params[:q]; r.cookies[:session] }
      end
      RUBY
    roda_fields(source).should eq([[{"session", "cookie"}], [{"q", "query"}, {"session", "cookie"}]])
  end

  it "excludes request reads on a shadowing handler argument" do
    source = "route { |r| r.post(Integer) { |r| r.params[:ghost]; JSON.parse(r.body.read)[:local]; params[:real] } }"
    roda_fields(source).first.should eq([{"real", "query"}])
  end

  it "does not confuse a request named params with the params hash" do
    source = "route { |params| params.get { params[:fake]; params.params[:real] } }"
    roda_fields(source).first.should eq([{"real", "query"}])
  end

  it "keeps the request receiver when a different capture shadows the helper" do
    source = "route { |r| r.get(Integer) { |request| request.env['HTTP_FAKE']; r.env['HTTP_LIVE'] } }"
    roda_fields(source).first.should eq([{"Live", "header"}])
  end
end
