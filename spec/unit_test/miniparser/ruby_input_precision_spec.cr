require "spec"
require "../../../src/miniparsers/ruby_request_extractor"
require "../../../src/miniparsers/ruby_body_extractor"
require "../../../src/miniparsers/ruby_route_extractor"
require "../../../src/miniparsers/webrick_extractor"
require "../../../src/miniparsers/padrino_route_extractor"

describe "Ruby input provenance" do
  cases = [
    {"reads explicit and safe navigation index calls", "params.[](:page); cookies&.[]('sid')", [{"page", "query"}, {"sid", "cookie"}]},
    {"reads Hash membership predicates", "params.key?(:page); params.has_key?(:sort); cookies.include?(:sid); headers.member?('Accept')", [{"page", "query"}, {"sort", "query"}, {"sid", "cookie"}, {"Accept", "header"}]},
    {"reads every selected slice key", "params.slice(:page, :sort, dynamic); cookies.slice!(:sid, :csrf)", [{"page", "query"}, {"sort", "query"}, {"sid", "cookie"}, {"csrf", "cookie"}]},
    {"invalidates a reassigned request collection", "params[:before]; params = {}; params[:fake]; cookies[:real]", [{"before", "query"}, {"real", "cookie"}]},
    {"follows a direct collection alias", "fields = params; fields[:page]", [{"page", "query"}]},
    {"follows wrapped and chained aliases", "fields = (params); other = fields; fields = {}; other.fetch(:page); fields[:fake]", [{"page", "query"}]},
    {"retains copied values after the original is rebound", "fields = params; params = {}; fields[:page]; params[:fake]", [{"page", "query"}]},
    {"follows the Rack environment through a request alias", "incoming = request; env = incoming.env; env['HTTP_X_TRACE']; env['HTTP_VERSION']", [{"X-Trace", "header"}]},
    {"invalidates dependent receivers when the request is rebound", "request = other; request.env['HTTP_FAKE']", [] of Tuple(String, String)},
    {"copies parallel aliases from the same pre-assignment state", "a, b = params, cookies; a[:page]; b[:sid]", [{"page", "query"}, {"sid", "cookie"}]},
    {"invalidates parallel and rest assignment targets", "params, *cookies = external; params[:fake]; cookies[:fake]", [] of Tuple(String, String)},
    {"keeps a proven collection across conditional default assignment", "fields = params; fields ||= {}; fields[:page]", [{"page", "query"}]},
    {"invalidates arithmetic assignment rather than copying its RHS", "fields = params; fields += cookies; fields[:fake]", [] of Tuple(String, String)},
    {"restores aliases hidden by block parameters", "fields = params; rows.each { |fields| fields[:fake] }; fields[:page]", [{"page", "query"}]},
    {"restores block local aliases without leaking new bindings", "fields = params; rows.each { |; fields| fields = cookies; fields[:sid] }; fields[:page]", [{"sid", "cookie"}, {"page", "query"}]},
    {"does not leak a new alias out of a block", "rows.each { fields = params; fields[:inside] }; fields[:fake]", [{"inside", "query"}]},
    {"isolates lambda parameters and their aliases", "fields = cookies; ->(fields) { fields[:fake] }; fields[:sid]", [{"sid", "cookie"}]},
    {"keeps branch reads while dropping ambiguous aliases at a join", "fields = params; if flag; fields = cookies; fields[:inside]; end; fields[:fake]", [{"inside", "cookie"}]},
    {"merges equal aliases from both branches", "if flag; fields = params; else; fields = params; end; fields[:page]", [{"page", "query"}]},
    {"starts each alternative with its own incoming bindings", "fields = params; if flag; fields = cookies; fields[:sid]; elsif other; fields[:page]; else; fields[:sort]; end", [{"sid", "cookie"}, {"page", "query"}, {"sort", "query"}]},
    {"does not leak aliases from a case without an else", "case mode; when :query; fields = params; fields[:page]; end; fields[:fake]", [{"page", "query"}]},
    {"does not assume an optional loop executed", "while flag; fields = params; fields[:page]; end; fields[:fake]", [{"page", "query"}]},
    {"does not inherit receivers inside singleton class declarations", "class << object; params[:fake]; end; params[:page]", [{"page", "query"}]},
    {"hides an exception variable that replaces a collection", "begin; params[:page]; rescue Error => params; params[:fake]; end", [{"page", "query"}]},
    {"reads argumentless collection getters with explicit parentheses", "request.env().fetch('HTTP_X_TRACE'); (params).[](:page)", [{"X-Trace", "header"}, {"page", "query"}]},
    {"keeps conditional modifier aliases inside their branch", "fields = params if flag; fields[:fake]", [] of Tuple(String, String)},
    {"does not establish an alias through a short circuit expression", "flag && (fields = params); fields[:fake]", [] of Tuple(String, String)},
    {"merges complete case alternatives", "case mode; when :a; fields = params; else; fields = params; end; fields[:page]", [{"page", "query"}]},
    {"preserves both aliases during a parallel swap", "a = params; b = cookies; a, b = b, a; a[:sid]; b[:page]", [{"sid", "cookie"}, {"page", "query"}]},
    {"does not expose a failed assignment to its rescue fallback", "(fields = params) rescue fields[:fake]; fields[:also_fake]", [] of Tuple(String, String)},
    {"initializes an unassigned local through a conditional default", "fields ||= params; fields[:page]", [{"page", "query"}]},
    {"does not assume an unknown conditional default executed", "fields = external; fields ||= params; fields[:fake]", [] of Tuple(String, String)},
    {"remembers unknown initializations at a branch join", "if flag; fields = external; end; fields ||= params; fields[:fake]", [] of Tuple(String, String)},
    {"keeps block-only local declarations out of later defaults", "rows.each { fields = external }; fields ||= params; fields[:page]", [{"page", "query"}]},
    {"keeps unknown block parameters out of conditional aliases", "rows.each { |fields| fields ||= params; fields[:fake] }", [] of Tuple(String, String)},
    {"invalidates literal replacements while retaining earlier aliases", "fields = params; params = 0; request = nil; fields[:page]; params[:fake]; request.env['HTTP_FAKE']", [{"page", "query"}]},
    {"preserves truthy input defaults and reads through indexed compound assignments", "params[:counter] += 1; fields = params; fields ||= 0; fields[:page]", [{"counter", "query"}, {"page", "query"}]},
    {"initializes known nil and false locals through input defaults", "fields = nil; fields ||= params; fields[:page]; jar = false; jar ||= cookies; jar[:sid]", [{"page", "query"}, {"sid", "cookie"}]},
    {"does not turn an unknown default into a known falsey value", "fields = external; fields ||= nil; fields ||= params; fields[:fake]", [] of Tuple(String, String)},
    {"copies known falsey locals without inventing unknown defaults", "fields = nil; other = fields; other ||= params; other[:page]", [{"page", "query"}]},
    {"merges nil and uninitialized paths as falsey defaults", "if flag; fields = nil; end; fields ||= params; fields[:page]", [{"page", "query"}]},
  ]

  cases.each do |title, source, expected|
    it title do
      Noir::RubyRequestExtractor.extract(source).map { |field| {field.name, field.type} }.sort!.should eq(expected.sort)
    end
  end

  it "tracks request aliases with custom collection mappings" do
    source = "incoming = req; fields = incoming.query; fields.fetch(:page); incoming.header['Accept']"
    mapping = {"req.query" => "query", "req.header" => "header"}
    Noir::RubyRequestExtractor.extract(source, mapping).map { |field| {field.name, field.type} }.sort!.should eq([{"Accept", "header"}, {"page", "query"}])
    mapping.should eq({"req.query" => "query", "req.header" => "header"})
  end

  it "never restores an initially shadowed receiver through an alias" do
    source = "incoming = request; incoming.env['HTTP_FAKE']; fields = params; fields[:fake]"
    Noir::RubyRequestExtractor.extract(source, shadowed: %w[request params]).should be_empty
    Noir::RubyRequestExtractor.extract("params ||= cookies; params[:fake]", shadowed: ["params"]).should be_empty
  end

  it "handles wide handlers without mixing unrelated locals or receiver aliases" do
    source = String.build do |io|
      4_000.times { |at| io << "local_#{at} = #{at}\n" }
      io << "fields = params; incoming = request; fields[:page]; incoming.env['HTTP_X_TRACE']\n"
      io << "request = other; incoming.env['HTTP_X_KEPT']; request.env['HTTP_FAKE']"
    end
    [source, "unused ||= external\n#{source}"].each do |variant|
      actual = Noir::RubyRequestExtractor.extract(variant).map(&.name).sort!
      actual.should eq(%w[X-Kept X-Trace page])
    end
  end
end

describe "Ruby body provenance" do
  cases = [
    {"reads JSON.load with request IO evidence", "JSON.load(request.body)[:name]", [{"name", "json"}]},
    {"reads Rack nested form parsing", "Rack::Utils.parse_nested_query(request.body.read).fetch(:user)", [{"user", "form"}]},
    {"rejects an unproven lowercase JSON receiver", "json.parse(request.body.read)[:fake]", [] of Tuple(String, String)},
    {"rejects argument-bearing body and string conversion helpers", "JSON.parse(request.body(:fake))[:fake]; JSON.parse(request.body.read.to_s(:fake))[:also_fake]", [] of Tuple(String, String)},
    {"invalidates body provenance when the request is reassigned", "request = other; JSON.parse(request.body.read)[:fake]", [] of Tuple(String, String)},
    {"keeps copied body IO after the request is reassigned", "io = request.body; request = other; JSON.parse(io.read)[:name]", [{"name", "json"}]},
    {"tracks a renamed request object", "incoming = request; JSON.parse(incoming.body.read)[:name]", [{"name", "json"}]},
    {"invalidates parsed data in parallel assignments", "data = JSON.parse(request.body.read); data, other = external; data[:fake]", [] of Tuple(String, String)},
    {"reads parallel raw and parsed aliases", "raw, other = request.body.read, nil; data = JSON.parse(raw); data[:name]", [{"name", "json"}]},
    {"does not leak a conditionally parsed alias", "if flag; data = JSON.parse(request.body.read); data[:name]; end; data[:fake]", [{"name", "json"}]},
    {"does not leak an alias initialized inside a block", "rows.each { data = JSON.parse(request.body.read); data[:name] }; data[:fake]", [{"name", "json"}]},
    {"reads explicit indices and selected parsed keys", "data = JSON.parse(request.body.read); data.[](:one); data.slice(:two, :three); data.key?(:four)", [{"one", "json"}, {"two", "json"}, {"three", "json"}, {"four", "json"}]},
    {"does not read body fields in singleton class declarations", "class << object; JSON.parse(request.body.read)[:fake]; end", [] of Tuple(String, String)},
    {"accepts explicit argumentless body and conversion calls", "JSON.parse(request.body().read().to_s())[:name]", [{"name", "json"}]},
    {"starts a rescue fallback with its incoming parsed alias", "data = JSON.parse(request.body.read); (data = {}) rescue data[:name]", [{"name", "json"}]},
    {"retains JSON memoization for a new local", "data ||= JSON.parse(request.body.read); data[:name]", [{"name", "json"}]},
    {"does not replace an unknown local with a conditional parse", "data = external; data ||= JSON.parse(request.body.read); data[:fake]", [] of Tuple(String, String)},
    {"retains JSON defaults after explicit nil initialization", "data = nil; data ||= JSON.parse(request.body.read); data[:name]", [{"name", "json"}]},
    {"keeps copied IO after a literal request replacement", "io = request.body; request = nil; JSON.parse(io.read)[:name]; JSON.parse(request.body.read)[:fake]", [{"name", "json"}]},
  ]

  cases.each do |title, source, expected|
    it title do
      Noir::RubyBodyExtractor.extract(source).map { |field| {field.name, field.type} }.sort!.should eq(expected.sort)
    end
  end
end

describe "Ruby combined input extraction" do
  it "admits whitespace-separated custom request chains through text gates" do
    source = "JSON.parse((rack . request).body.read)[:name]"
    Noir::RubyBodyExtractor.extract(source, "rack.request").map(&.name).should eq(["name"])
    Noir::RubyRequestExtractor.extract(source, body_request: "rack.request").map(&.name).should eq(["name"])
  end

  it "keeps query, cookies and body provenance in one context" do
    source = "fields = params; fields[:page]; data = JSON.parse(request.body.read); data[:name]; cookies.fetch(:sid)"
    actual = Noir::RubyRequestExtractor.extract(source, body_request: "request")
    actual.map { |field| {field.name, field.type} }.sort!.should eq([{"name", "json"}, {"page", "query"}, {"sid", "cookie"}])
  end

  it "isolates body request names and caller mutations in the cache" do
    source = "params[:page]; JSON.parse(request.body.read)[:one]; JSON.parse(req.body.read)[:two]"
    first = Noir::RubyRequestExtractor.extract(source, body_request: "request")
    first.clear
    Noir::RubyRequestExtractor.extract(source, body_request: "request").map(&.name).sort!.should eq(%w[one page])
    Noir::RubyRequestExtractor.extract(source, body_request: "req").map(&.name).sort!.should eq(%w[page two])
    Noir::RubyRequestExtractor.extract(source).map(&.name).should eq(["page"])
    Noir::ExtractionResultCache.clear_all
    Noir::RubyRequestExtractor.extract(source, body_request: "request").size.should eq(2)
  end

  it "applies outer shadowing to collection and body roots together" do
    source = "params[:fake]; JSON.parse(request.body.read)[:fake]; cookies[:sid]"
    actual = Noir::RubyRequestExtractor.extract(source, shadowed: %w[request params], body_request: "request")
    actual.map(&.name).should eq(["sid"])
  end

  it "requires Sinatra handler evidence while preserving callback registrations" do
    source = "get('/client'); get('/inline') {}; get('/callback', &handler)"
    Noir::RubyRouteExtractor.extract(source, require_block: true).map(&.path).should eq(%w[/inline /callback])
    Noir::RubyRouteExtractor.extract("get('/compatibility')").map(&.path).should eq(["/compatibility"])
  end

  it "owns flattened literal arrays and reads inline and explicit hash keywords" do
    index = Noir::RubySourceIndex.parse("route [:get, [:post, :put]], '/items', {path: '/api'}, to: 'show'")
    call = index.calls.first
    values = call.arguments.first.values
    values.should eq(%w[get post put])
    values.clear
    call.arguments.first.values.should eq(%w[get post put])
    call.keyword("path").try(&.value).should eq("/api")
    call.keyword("to").try(&.value).should eq("show")
    call.keyword("unknown").should be_nil
  end
end

describe "Ruby registration provenance" do
  it "retains outer handler parameters for adapter input contexts" do
    source = "get('/items') { |params, request| params&.[](:ghost) }; get('/plain') { params[:page] }"
    Noir::RubyRouteExtractor.extract(source).map(&.parameters).should eq([%w[params request], [] of String])
    Noir::PadrinoRouteExtractor.extract("post :create do |params, request| params[:ghost]; end").first.parameters.should eq(%w[params request])
  end

  it "keeps WEBrick method branches separate when a request is copied" do
    source = <<-RUBY
      server.mount_proc('/inputs') do |req, res|
        case (req) . request_method()
        when 'GET'
          label = '한글'
          incoming = (req)
          incoming.query[:page]
        when 'POST'
          req.query[:name]
        end
      end
      RUBY
    call = Noir::RubySourceIndex.parse(source).calls.find!(&.name.==("mount_proc"))
    handlers = Noir::WebrickExtractor.handlers(call)
    handlers.each { |handler| handler.body.count('\n').should eq(call.body.to_s.count('\n')) }
    actual = handlers.to_h do |handler|
      {handler.verb, Noir::WebrickExtractor.parameters(handler).map(&.name)}
    end
    actual.should eq({"GET" => ["page"], "POST" => ["name"]})
  end

  it "keeps projected inline WEBrick branches valid without adding source lines" do
    source = "case req.request_method; when 'GET'; req.query[:page]; when 'POST'; req.query[:name]; end"
    bodies = Noir::RubyCaseBranches.bodies(source, "req", "request_method", %w[GET POST])
    bodies.size.should eq(2)
    bodies.each_value do |body|
      body.count('\n').should eq(0)
      Noir::TreeSitter.parse_ruby(body) { |root| Noir::TreeSitter.node_has_error?(root).should be_false }
    end
  end

  it "preserves WEBrick collection and cookie ordering before parsed bodies" do
    source = "JSON.parse(req.body.to_s)[:name]; req.query[:page]; req.cookies.find { |cookie| cookie.name.eql?('sid') }"
    handler = Noir::WebrickExtractor::Handler.new("POST", source, 1, "req")
    Noir::WebrickExtractor.parameters(handler).map(&.name).should eq(%w[page sid name])
  end

  it "keeps uncertain WEBrick request rebinding out of method projection" do
    source = "req = other; case req.request_method; when 'GET'; params[:page]; when 'POST'; params[:name]; end"
    Noir::RubyCaseBranches.bodies(source, "req", "request_method", %w[GET POST]).should be_empty
    source = "rows.each { |req| req }; case req.request_method; when 'GET'; params[:page]; when 'POST'; params[:name]; end"
    Noir::RubyCaseBranches.bodies(source, "req", "request_method", %w[GET POST]).should be_empty
  end

  it "ignores route-shaped calls inside method definitions" do
    source = "def helper; get('/fake') {}; end; def self.helper; post('/fake') {}; end; get('/real') {}"
    Noir::RubyRouteExtractor.extract(source).map(&.path).should eq(["/real"])
  end

  it "distinguishes an outbound ancestor from a route registration" do
    source = "client.get('/remote') { get('/registered') {} }; get('/handler') { get('/fake') }"
    Noir::RubyRouteExtractor.extract(source).map(&.path).should eq(["/registered", "/handler"])
  end

  it "recognizes LINK and UNLINK at the candidate gate and extractor" do
    source = "link('/related') {}; unlink('/related') {}"
    Noir::RubyRouteExtractor.candidate?(source).should be_true
    Noir::RubyRouteExtractor.extract(source).map(&.methods).should eq([["LINK"], ["UNLINK"]])
  end

  it "preserves explicit self namespace prefixes" do
    source = "self.namespace('/api') { self.get('/items') {} }; client.namespace('/outbound') { get('/plain') {} }"
    Noir::RubyRouteExtractor.extract(source).map { |route| {route.path, route.prefixes} }.should eq([
      {"/items", ["/api"]}, {"/plain", [] of String},
    ])
  end
end
