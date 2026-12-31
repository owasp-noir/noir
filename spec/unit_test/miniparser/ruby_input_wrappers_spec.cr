require "spec"
require "../../../src/miniparsers/ruby_request_extractor"
require "../../../src/miniparsers/hanami_action_extractor"

describe "Ruby Rack candidate filtering" do
  it "isolates cached results across handler shadows" do
    source = "params[:page]; self.params[:explicit]"
    Noir::RubyRequestExtractor.extract_rack(source).map(&.name).should eq(%w[page explicit])
    Noir::RubyRequestExtractor.extract_rack(source, ["params"]).map(&.name).should eq(["explicit"])
    Noir::RubyRequestExtractor.extract_rack(source, [] of String).map(&.name).should eq(%w[page explicit])
    Noir::RubyRequestExtractor.extract_rack(source).map(&.name).should eq(%w[page explicit])
  end

  it "returns independently owned results for unrelated handlers" do
    source = "logger.info('done'); service.call(:item)"
    first = Noir::RubyRequestExtractor.extract_rack(source)
    first << Noir::RubyRequestExtractor::Parameter.new("ghost", "query")
    Noir::RubyRequestExtractor.extract_rack(source).should be_empty
  end

  it "keeps every request input root eligible" do
    cases = [
      {"param[:page]", "query:page"},
      {"params[:page]", "query:page"},
      {"headers['Accept']", "header:Accept"},
      {"cookies[:sid]", "cookie:sid"},
      {"JSON.parse(request.body.read)[:name]", "json:name"},
      {"self.request.env['HTTP_X_TRACE']", "header:X-Trace"},
    ]
    cases.each do |source, expected|
      Noir::RubyRequestExtractor.extract_rack(source).map { |param| "#{param.type}:#{param.name}" }.should eq([expected])
    end
  end

  it "does not infer inputs from root substrings alone" do
    source = "parametric[:ghost]; myheaders[:ghost]; logger.info('cookies[:ghost]')"
    Noir::RubyRequestExtractor.extract_rack(source).should be_empty
  end
end

describe "Ruby input helper contexts" do
  it "isolates helper and local collection cache contexts" do
    source = "if false; params = other; end; params[:local]; self.params[:helper]"
    Noir::RubyRequestExtractor.extract(source).map(&.name).should eq(["local"])
    Noir::RubyRequestExtractor.extract(source, helpers: ["params"]).map(&.name).should eq(["helper"])
    Noir::RubyRequestExtractor.extract(source).map(&.name).should eq(["local"])
  end

  it "keeps custom request locals independent of a helper declaration" do
    source = "if false; params = other; request = other; end; params[:ghost]; self.params[:page]; request.params[:sort]"
    Noir::RubyRequestExtractor.extract(source, Noir::HanamiActionExtractor::COLLECTIONS, helpers: ["params"]).map(&.name).should eq(%w[page sort])
  end

  it "honors a handler parameter that shadows an implicit helper" do
    source = "params[:ghost]; self.params[:page]"
    Noir::RubyRequestExtractor.extract(source, shadowed: ["params"], helpers: ["params"]).map(&.name).should eq(["page"])
  end

  it "uses the helper context in Hanami action methods" do
    source = "class Show < Hanami::Action; def handle(request, response); if false; params = other; end; params[:ghost]; self.params[:page]; request.params[:sort]; end; end"
    Noir::HanamiActionExtractor.extract(source).reads.map(&.name).should eq(%w[page sort])
  end
end

describe "Ruby input wrappers" do
  cases = [
    {"copies a Hash converted with to_h", "fields = params.to_h; fields[:page]", "query:page"},
    {"copies a Hash converted with to_hash", "fields = params.to_hash; fields[:page]", "query:page"},
    {"follows a duplicated collection", "fields = cookies.dup; fields[:sid]", "cookie:sid"},
    {"follows a cloned collection", "fields = headers.clone; fields['Accept']", "header:Accept"},
    {"follows a frozen collection", "params.freeze[:page]", "query:page"},
    {"follows an identity wrapper", "params.itself[:page]", "query:page"},
    {"follows a compacted Hash", "fields = params.compact; fields[:page]", "query:page"},
    {"preserves request descendants through a copy", "incoming = request.dup; incoming.params[:page]; incoming.cookies[:sid]", "cookie:sid query:page"},
    {"rejects a to_h block that replaces keys", "params.to_h { |key, value| [:local, value] }[:ghost]", ""},
    {"rejects invalid arguments to a wrapper", "params.dup(:invalid)[:ghost]", ""},
    {"rejects copies of unrelated values", "other.dup[:ghost]; other.to_h[:ghost]", ""},
    {"preserves custom collection types through conversion", "request.cookies.to_h.fetch(:sid)", "cookie:sid"},
    {"parses a body read with gets", "JSON.parse(request.body.gets)[:name]", "json:name"},
    {"parses a body read with readline", "JSON.parse(request.body.readline)[:name]", "json:name"},
    {"parses a body read with readpartial", "JSON.parse(request.body.readpartial(4096))[:name]", "json:name"},
    {"parses a body read with read_nonblock", "JSON.parse(request.body.read_nonblock(4096))[:name]", "json:name"},
    {"parses a body read with sysread", "JSON.parse(request.body.sysread(4096))[:name]", "json:name"},
    {"parses a String body converted with to_str", "JSON.parse(request.body.read.to_str)[:name]", "json:name"},
    {"preserves parsed body provenance through freeze", "data = JSON.parse(request.body.read).freeze; data[:name]", "json:name"},
    {"rejects a nonrequest stream", "JSON.parse(other.body.gets)[:ghost]", ""},
    {"rejects integer body readers", "JSON.parse(request.body.getbyte)[:ghost]", ""},
    {"rejects conversion of raw bytes to a Hash", "JSON.parse(request.body.read.to_h)[:ghost]", ""},
    {"keeps bounded body reads", "JSON.parse(request.body.read(4096))[:name]", "json:name"},
    {"rejects a body string conversion with arguments", "JSON.parse(request.body.to_s(1))[:ghost]", ""},
    {"rejects a stream description as body bytes", "JSON.parse(request.body.to_s)[:ghost]", ""},
    {"rejects a stream string coercion as body bytes", "JSON.parse(request.body.to_str)[:ghost]", ""},
  ]

  cases.each do |name, source, expected|
    it name do
      Noir::RubyRequestExtractor.extract_rack(source).map { |param| "#{param.type}:#{param.name}" }.sort!.should eq(expected.split)
    end
  end
end

describe "Ruby input accessor boundaries" do
  it "ignores comments when validating index and accessor arity" do
    source = "params[ # key\n:page # done\n]; params.key?( # key\n:sort # done\n)"
    Noir::RubyRequestExtractor.extract_rack(source).map(&.name).should eq(%w[page sort])
  end

  it "rejects excessive accessor arguments even with comments" do
    source = "params.fetch(:ghost, # default\n:default, # extra\n:extra)"
    Noir::RubyRequestExtractor.extract_rack(source).should be_empty
  end

  it "preserves index precedence when the same key was first read by a call" do
    source = "params.fetch(:page); cookies.fetch(:sid); params[:page]; params[:sort]; params.fetch(:page)"
    Noir::RubyRequestExtractor.extract_rack(source).map(&.name).should eq(%w[page sort sid])
  end

  cases = [
    {"rejects an invalid index arity", "params[:ghost, :extra]", ""},
    {"rejects an invalid membership arity", "params.key?(:ghost, :extra)", ""},
    {"rejects an invalid fetch arity", "params.fetch(:ghost, :default, :extra)", ""},
    {"rejects an empty dig", "params.dig", ""},
    {"keeps known plural keys beside a dynamic splat", "params.values_at(:page, *names, :sort)", "query:page query:sort"},
    {"reads a Hash association by key", "params.assoc(:page)", "query:page"},
    {"reads and consumes a deleted request key", "params.delete(:page)", "query:page"},
    {"reads every extracted Hash key", "params.extract!(:page, :sort)", "query:page query:sort"},
    {"deduplicates repeated index reads", "params[:page]; params[:page]; params[:page]", "query:page"},
    {"deduplicates repeated accessor reads", "params.fetch(:page); params.fetch(:page)", "query:page"},
    {"keeps equal names from different input types", "params[:id]; cookies[:id]", "cookie:id query:id"},
    {"keeps defaults as independent request reads", "params.fetch(:page, cookies[:sid])", "cookie:sid query:page"},
  ]

  cases.each do |name, source, expected|
    it name do
      Noir::RubyRequestExtractor.extract_rack(source).map { |param| "#{param.type}:#{param.name}" }.sort!.should eq(expected.split)
    end
  end
end
