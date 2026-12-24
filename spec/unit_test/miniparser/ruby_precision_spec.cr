require "spec"
require "../../../src/miniparsers/ruby_route_extractor"
require "../../../src/miniparsers/ruby_request_extractor"
require "../../../src/miniparsers/ruby_body_extractor"
require "../../../src/miniparsers/hanami_action_extractor"

describe "Ruby analyzer precision" do
  it "admits slash-delimited regex registrations through the candidate filter" do
    source = %q(get /\/items/ do end)
    Noir::RubyRouteExtractor.candidate?(source).should be_true
    Noir::RubyRouteExtractor.extract(source).map(&.path).should eq(["/items"])
  end

  it "admits Ruby line continuations before a route argument" do
    source = "get \\\n  '/continued' do end"
    Noir::RubyRouteExtractor.candidate?(source).should be_true
    Noir::RubyRouteExtractor.extract(source).map(&.path).should eq(["/continued"])
  end

  it "reads percent quoted and interpolated route paths" do
    source = <<-'RUBY'
      get %q{/percent} do end
      get %Q{/items/#{id}} do end
      get %(/short) do end
      RUBY
    Noir::RubyRouteExtractor.extract(source).map(&.path).should eq(["/percent", "/items/{id}", "/short"])
  end

  it "decodes single quoted escapes without inventing interpolation" do
    source = <<-'RUBY'
      get '/it\'s' do end
      get '/#{literal}' do end
      get %q{/#{also_literal}} do end
      get "/escaped/\#{literal}" do end
      RUBY
    Noir::RubyRouteExtractor.extract(source).map(&.path).should eq(["/it's", "/\#{literal}", "/\#{also_literal}", "/escaped/\#{literal}"])
  end

  it "reads fetch and dig consistently across query, cookie, header and custom collections" do
    source = <<-RUBY
      params.dig(:filter, :name)
      cookies.fetch(:session)
      headers.fetch('Accept')
      request . env.fetch('HTTP_X_TRACE_ID')
      request.env.dig('HTTP_VERSION')
      request.env.fetch('CONTENT_TYPE')
      RUBY
    Noir::RubyRequestExtractor.extract(source).map { |p| {p.name, p.type} }.should eq([
      {"filter", "query"}, {"session", "cookie"}, {"Accept", "header"}, {"X-Trace-Id", "header"},
    ])
    Noir::RubyRequestExtractor.extract("request . headers.dig('X-Id')", {"request.headers" => "header"}).map(&.name).should eq(["X-Id"])
  end

  it "ignores writes and declaration scopes but preserves compound reads and RHS reads" do
    source = <<-RUBY
      headers['X-Response'] = 'set'
      params[:derived] = params[:input]
      params[:counter] += 1
      def helper; params[:hidden]; end
      class Helper; params[:class_field]; end
      module Other; params.fetch(:module_field); end
      params.fetch(:visible)
      RUBY
    Noir::RubyRequestExtractor.extract(source).map(&.name).should eq(%w[input counter visible])
  end

  it "keeps executable interpolation and ignores documentation and data sections" do
    source = <<-'RUBY'
      quoted = 'params[:ghost]'
      actual = "#{params[:live]}"
      params[:live]
      __END__
      params[:data]
      RUBY
    Noir::RubyRequestExtractor.extract(source).map(&.name).should eq(["live"])
  end

  it "distinguishes parallel assignment targets from the values they consume" do
    source = "params[:out], headers['X-Set'] = params[:in], headers['Accept']"
    Noir::RubyRequestExtractor.extract(source).map(&.name).should eq(["in", "Accept"])
  end

  it "restores request receivers after block parameters shadow them" do
    source = <<-RUBY
      records.each do |params|
        params[:local]
        params.fetch(:also_local)
        cookies[:inside]
      end
      records.each { |request| request.env['HTTP_FAKE'] }
      params[:outside]
      request.env['HTTP_REAL']
      RUBY
    Noir::RubyRequestExtractor.extract(source).map(&.name).should eq(["inside", "outside", "Real"])
  end

  it "respects lambda and block-local request names" do
    source = <<-RUBY
      ->(params) { params[:local] }
      rows.each { |; params| params[:block_local] }
      params[:outside]
      RUBY
    Noir::RubyRequestExtractor.extract(source).map(&.name).should eq(["outside"])
  end

  it "preserves whole-action Hanami field coverage alongside its handler and plugs" do
    source = <<-RUBY
      class Show < Hanami::Action
        plug :authenticate
        def handle(request, response)
          request.params.dig(:filter, :name)
        end
        def authenticate(request, response)
          request.cookies.fetch(:session)
        end
        def unused(request, response)
          request.headers['X-Unused']
        end
      end
      RUBY
    action = Noir::HanamiActionExtractor.extract(source)
    action.reads.map(&.name).should eq(%w[filter session X-Unused])
    action.bodies.size.should eq(2)
  end

  it "normalizes only single-expression wrapped request receivers" do
    source = <<-RUBY
      (params)[:page]
      (request . env).fetch('HTTP_X_TRACE')
      (other; params)[:uncertain]
      RUBY
    Noir::RubyRequestExtractor.extract(source).map(&.name).should eq(["page", "X-Trace"])
  end

  it "preserves parentheses around range and collection receivers for route loops" do
    index = Noir::RubySourceIndex.parse("(1..2).each { |i| i }; (%w[a b]).each { |item| item }")
    index.calls.map(&.receiver).should eq(["(1..2)", "(%w[a b])"])
  end

  it "reads quoted literal symbol keys while leaving dynamic symbols unresolved" do
    source = <<-'RUBY'
      params[:"cursor"]
      cookies[:'session-id']
      headers[%s(X-Token)]
      params[:"#{runtime_key}"]
      RUBY
    Noir::RubyRequestExtractor.extract(source).map(&.name).should eq(%w[cursor session-id X-Token])
  end

  it "excludes JSON body writes but retains their RHS and compound reads" do
    source = <<-RUBY
      data = JSON.parse(request.body.read)
      data[:server] = data[:client]
      data[:counter] += 1
      data[:a], data[:b] = data[:input], 1
      RUBY
    Noir::RubyBodyExtractor.extract(source).map(&.name).should eq(%w[client counter input])
  end

  it "accepts standard Rack and WEBrick form parsers with evidence of the request body" do
    source = <<-RUBY
      Rack::Utils.parse_query(request.body.read)[:form]
      WEBrick::HTTPUtils.parse_query(request.body.read)[:webrick_form]
      Custom.parse_query(request.body.read)[:not_form]
      JSON.parse(File.read('example'))[:not_json]
      RUBY
    Noir::RubyBodyExtractor.extract(source).map { |p| {p.name, p.type} }.should eq([{"form", "form"}, {"webrick_form", "form"}])
  end

  it "clears body bindings when an extractor instance is reused" do
    extractor = Noir::RubyBodyExtractor.new("request")
    extractor.extract("data = JSON.parse(request.body.read); data[:first]").map(&.name).should eq(["first"])
    extractor.extract("data[:stale]").should be_empty
  end
end

describe "Ruby body alias precision" do
  it "follows a raw request IO through read and parsed aliases" do
    source = <<-RUBY
      io = request.body
      raw = io.read
      data = ::JSON.parse(raw)
      alias_data = data
      alias_data[:name]
      raw = 'fixture'
      JSON.parse(raw)[:fake]
      RUBY
    Noir::RubyBodyExtractor.extract(source).map(&.name).should eq(["name"])
  end

  it "suspends shadowed parsed bindings only for the block that declares them" do
    source = <<-RUBY
      data = JSON.parse(request.body.read)
      rows.each do |data|
        data[:fake]
      end
      data[:real]
      RUBY
    Noir::RubyBodyExtractor.extract(source).map(&.name).should eq(["real"])
  end

  it "ignores body parsers on a shadowed request and restores the real request" do
    source = <<-RUBY
      rows.each { |request| JSON.parse(request.body.read)[:local] }
      JSON.parse(request.body.read)[:real]
      RUBY
    Noir::RubyBodyExtractor.extract(source).map(&.name).should eq(["real"])
  end
end

describe "Ruby request result caching" do
  it "isolates caller mutations and collection mappings on identical source" do
    source = "params[:page]; request.params[:cursor]"
    first = Noir::RubyRequestExtractor.extract(source)
    first.clear
    Noir::RubyRequestExtractor.extract(source).map(&.name).should eq(["page"])
    Noir::RubyRequestExtractor.extract(source, {"params" => "json"}).map(&.type).should eq(["json"])
    Noir::RubyRequestExtractor.extract(source, {"request.params" => "query"}).map(&.name).should eq(["cursor"])
    Noir::ExtractionResultCache.clear_all
    Noir::RubyRequestExtractor.extract(source).map(&.type).should eq(["query"])
  end

  it "does not reuse a mapping after its parameter type changes" do
    source = "fields[:name]"
    collections = {"fields" => "query"}
    Noir::RubyRequestExtractor.extract(source, collections).first.type.should eq("query")
    collections["fields"] = "form"
    Noir::RubyRequestExtractor.extract(source, collections).first.type.should eq("form")
  end
end
