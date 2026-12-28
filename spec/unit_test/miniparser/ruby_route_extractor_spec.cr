require "spec"
require "../../../src/miniparsers/ruby_route_extractor"

private alias Extractor = Noir::RubyRouteExtractor

private DEFINITIONS = "A = '/a'\nBARE = 'bare'\nNONE = nil\nPAIRS = { provides: :json }.freeze\nLIST = %w[/a /b]\nENVED = ENV['X']"

private def view(source = "", definitions = DEFINITIONS) : Noir::RubyConstantTable::View
  constants = Noir::RubyConstantTable.new
  index = Noir::RubySourceIndex.parse(source)
  constants.add("defs.rb", definitions, Noir::RubySourceIndex.parse(definitions))
  constants.add("app.rb", source, index)
  constants.view("app.rb", index.scopes)
end

private def resolve(expression : String) : {String, Bool}?
  argument = Noir::RubySourceIndex.parse("namespace(#{expression})").calls.first.arguments.first
  Extractor.resolve(argument, nil, view).try { |part| {part.text, part.known} }
end

private def paths(source : String) : Array(String)
  Extractor.extract(source, view: view(source)).map { |route| Extractor.join(route.prefixes + [route.path]) }
end

describe Noir::RubyRouteExtractor do
  it "resolves what adds nothing to a path to nil" do
    ["nil", "NONE", "provides: :json", "{ provides: :json }", "&block", ":name", "%w[/a /b]"].each { |code| resolve(code).should be_nil }
  end

  it "resolves literals and constants with a certain value to their text" do
    {
      "'/lit'" => "/lit", "'bare'" => "bare", "%q{/lit}" => "/lit", "%r{/r/([0-9]+)}" => "/r/:param1",
      "A" => "/a", "::A" => "/a", "BARE" => "bare", "A.freeze" => "/a", "(A)" => "/a",
      "\"\#{A}/b\"" => "/a/b", "A + '/b'" => "/a/b", "'/a' + '/b'" => "/a/b", "'/v' \"\#{A}\"" => "/v/a",
    }.each { |code, text| resolve(code).should eq({text, true}) }
  end

  it "resolves anything else to a placeholder" do
    {
      "ENVED" => "{ENVED}", "Gone::NAME" => "{NAME}", "LIST" => "{LIST}", "ENV.fetch('X', '/x')" => "{ENV}", "A ? '/x' : '/y'" => "{A}",
      "local" => "{local}", "@at" => "{at}", "self.at" => "{at}", "at(1)" => "{at}", "A + '/' + id" => "/a/{id}", "A + at(1)" => "/a{at}",
      "\"\#{A}/\#{id}\"" => "/a/{id}", "\"/\#{Gone::NAME}/\#{ENV['X']}\"" => "/{NAME}/{ENV['X']}",
    }.each { |code, text| resolve(code).should eq({text, false}) }
  end

  it "joins parts as text and gives a placeholder its own segment" do
    Extractor.join(["/head", "tail", "/t"]).should eq("/headtail/t")
    Extractor.join(["/a", "{X}", "/t"]).should eq("/a/{X}/t")
    Extractor.join(["/a/", "{X}"]).should eq("/a/{X}")
  end

  it "leaves out routes no request reaches and bare paths without a value" do
    paths("namespace(BARE) { get('/x') {} }\nnamespace('/h') { namespace(BARE) { get('/x') {} } }").should eq(["/hbare/x"])
    paths("get(A) {}\nget(BARE) {}\nget(ENVED) {}\nget(id) {}\nget(A + id) {}\nroute(:put, A) {}").should eq(["/a", "/a"])
    paths("S = '/s/'\nnamespace(S) { get('/x') {} }\nnamespace('/s/') { get('/y') {} }\nnamespace('/') { get('/z') {} }").should be_empty
    paths("namespace('/s/') { get('/?') {} }\nnamespace(%r{/s/}) { get('/y') {} }").should eq(["/s//?", "/s//y"])
  end

  it "adds nothing for a prefix that may start with nothing" do
    paths("namespace('(/:lang)?') { get('/x') {} }\nnamespace('*') { get('/y') {} }").should eq(["/x", "/y"])
    paths("LANG = '(/:lang)?'\nnamespace(LANG) { get('/x') {} }\nget(\"\#{LANG}/y\") {}").should eq(["/x", "/{LANG}/y"])
  end

  it "tells conditions from a path where they are given" do
    source = <<-RUBY
      class One; opts = { provides: :json }; namespace(opts) { get('/one') {} }; end
      class Two; opts = '/two'; namespace(opts) { get('/two') {} }; end
      class Three; def self.opts = PAIRS.dup; namespace(opts) { get('/three') {} }; end
      namespace(PAIRS.merge(at(1))) { get('/four') {} }
      namespace(LIST[0]) { get('/five') {} }
      namespace(Gone::NAME) { get('/six') {} }
      RUBY
    paths(source).should eq(["/one", "/{opts}/two", "/three", "/four", "/{LIST}/five", "/six"])
    mapped = Noir::RubySourceIndex.parse("opts = '/a'\nmap(opts) {}").calls.first.arguments.first
    Extractor.resolve(mapped, nil, view(source)).try(&.text).should eq("{opts}")
  end

  it "reads as before without a view" do
    source = "namespace(A) { get('/x') {} }\nnamespace('bare') { get('/y') {} }\nget(A) {}\nget(\"\#{A}/z\") {}"
    Extractor.extract(source).map { |route| {route.prefixes, route.path} }.should eq([{[] of String, "/x"}, {[] of String, "/y"}, {[] of String, "{A}/z"}])
    Extractor.candidate?("get PING do").should be_false
    Extractor.candidate?("get PING do", constants: true).should be_true
    Extractor.candidate?("widget PING do", constants: true).should be_false
  end

  it "names the constants that prefixes, paths and mappings read" do
    source = <<-'RUBY'
      namespace(A, B) { get("#{C}/x", D) {} }
      map(E) { run Rack::URLMap.new(F => App, '/g' => Other) }
      list.map(G)
      def build; get(H) {}; end
      RUBY
    Extractor.constant_names(source).should eq(%w[A C F])
    Extractor.constant_names(source, %w[namespace map]).should eq(%w[A C E F])
    Extractor.constant_names("opts = X + at(1)\nnamespace(opts) {}\nnamespace(Y.z) {}").should eq(%w[X Y])
  end
end

describe Noir::RubyConstantTable do
  it "skips the ancestors of the framework it is asked for" do
    source = "class One < Grape::API; end\nclass Two < Sinatra::Base; end"
    constants = Noir::RubyConstantTable.new
    constants.add("a.rb", source, Noir::RubySourceIndex.parse(source))
    constants.dependencies(Set{"One", "Two"}).should eq(Set{"Sinatra::", "Base"})
    constants.dependencies(Set{"One", "Two"}, "Sinatra").should eq(Set{"Grape::", "API"})
  end
end
