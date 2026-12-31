require "spec"
require "../../../src/miniparsers/ruby_request_extractor"

describe "Ruby input control flow" do
  cases = [
    {"skips a false if arm", "if false; params[:ghost]; else; cookies[:sid]; end", "cookie:sid"},
    {"skips a true unless arm", "unless true; params[:ghost]; else; headers['Accept']; end", "header:Accept"},
    {"preserves an alias across a false modifier", "fields = params; fields = cookies if false; fields[:page]", "query:page"},
    {"commits an unconditional unless modifier", "fields = params unless false; fields[:page]", "query:page"},
    {"reads only the selected ternary arm", "false ? params[:ghost] : cookies[:sid]", "cookie:sid"},
    {"selects a statically true elsif", "if false; params[:ghost]; elsif true; cookies[:sid]; else; headers['Ghost']; end", "cookie:sid"},
    {"recognizes a nil local condition", "flag = nil; if flag; params[:ghost]; else; params[:page]; end", "query:page"},
    {"treats zero as truthy", "flag = 0; if flag; params[:page]; else; cookies[:ghost]; end", "query:page"},
    {"treats an empty string as truthy", "flag = ''; unless flag; params[:ghost]; else; params[:page]; end", "query:page"},
    {"treats an empty array as truthy", "flag = []; if flag; params[:page]; else; cookies[:ghost]; end", "query:page"},
    {"treats an empty hash as truthy", "flag = {}; flag ? params[:page] : cookies[:ghost]", "query:page"},
    {"negates a proven request collection", "if !params; cookies[:ghost]; else; params[:page]; end", "query:page"},
    {"recognizes keyword negation", "if not nil; params[:page]; else; cookies[:ghost]; end", "query:page"},
    {"unwraps a parenthesized condition", "if ((false)); params[:ghost]; else; params[:page]; end", "query:page"},
    {"keeps assignments from an evaluated condition", "if (fields = params); fields[:page]; else; cookies[:ghost]; end; fields[:sort]", "query:page query:sort"},
    {"commits the sole reachable alias", "if true; fields = params; else; fields = cookies; end; fields[:page]", "query:page"},
    {"keeps unknown branches conservative", "if flag; fields = params; fields[:page]; else; fields = cookies; fields[:sid]; end; fields[:ghost]", "cookie:sid query:page"},
    {"selects nested known conditions independently", "if true; if false; cookies[:ghost]; else; fields = params; end; end; fields[:page]", "query:page"},
    {"keeps parsed JSON truth uncertain", "data = JSON.parse(request.body.read); if data; params[:page]; else; cookies[:sid]; end", "cookie:sid query:page"},
    {"evaluates interpolation before choosing an arm", "if \"\#{params[:page]}\"; cookies[:sid]; else; headers['Ghost']; end", "cookie:sid query:page"},
    {"declares a helper local in a skipped arm", "if false; params = other; end; params[:ghost]; self.params[:page]", "query:page"},
    {"declares skipped else locals after the selected arm", "if true; params[:page]; else; params = other; end; params[:ghost]", "query:page"},
    {"keeps declarations inside skipped blocks local to the block", "if false; rows.each { params = other }; end; params[:page]", "query:page"},
    {"uses the condition value before an arm changes it", "flag = true; fields = flag ? (flag = nil; params) : cookies; fields[:page]", "query:page"},
    {"uses a conjunction left value before the right changes it", "flag = params; fields = flag && (flag = nil; cookies); fields[:sid]", "cookie:sid"},
    {"declares helper locals in a skipped loop", "while false; request = other; end; request.params[:ghost]; self.params[:page]", "query:page"},
    {"defaults a nil value returned by a missing else", "fields = if false; params; end; fields ||= cookies; fields[:sid]", "cookie:sid"},
    {"captures a returned helper before a skipped else declares it", "fields = if true; params; else; params = other; end; fields[:page]; params[:ghost]", "query:page"},
    {"uses evaluated logical operands in a condition", "if (flag = params) && (flag = nil; cookies); params[:page]; else; headers['Ghost']; end", "query:page"},
    {"captures a logical left value before a skipped right declaration", "fields = params || (params = other); fields[:page]; params[:ghost]", "query:page"},
    {"keeps differing Hash inputs truthy after a ternary join", "fields = flag ? params : cookies; fields ||= headers['Ghost']", ""},
    {"keeps differing Hash inputs truthy after a statement join", "fields = params; if flag; fields = cookies; end; fields ||= headers['Ghost']", ""},
    {"recognizes a direct Hash conversion condition", "if params.to_h; cookies[:sid]; else; params[:ghost]; end", "cookie:sid"},
    {"evaluates nested logical return values before outer short circuiting", "((flag = params) && (flag = nil; cookies)) && headers['Accept']", "header:Accept"},
    {"keeps an arbitrary alternative truth uncertain", "fields = flag ? params : external; fields ||= cookies[:sid]", "cookie:sid"},
    {"keeps a parsed JSON alternative truth uncertain", "fields = flag ? JSON.parse(request.body.read) : params; fields ||= cookies[:sid]", "cookie:sid"},
    {"declares a pattern local in a skipped arm", "if false; row => {params:}; end; params[:ghost]; self.params[:page]", "query:page"},
    {"declares a rescue local in a skipped arm", "if false; begin; nil; rescue Error => request; end; end; request.params[:ghost]; self.params[:page]", "query:page"},
    {"preserves existing locals across skipped pattern captures", "params = cookies; if false; row => {params:}; end; params[:sid]", "cookie:sid"},
  ]

  cases.each do |name, source, expected|
    it name do
      Noir::RubyRequestExtractor.extract_rack(source).map { |param| "#{param.type}:#{param.name}" }.sort!.should eq(expected.split)
    end
  end
end

describe "Ruby raw body condition review" do
  it "isolates nullable body and stream cache contexts" do
    source = "if req.body; JSON.parse(req.body)[:name]; else; req.query[:fallback]; end"
    collections = {"req.query" => "query"}
    Noir::RubyRequestExtractor.extract(source, collections, body_request: "req").map(&.name).sort!.should eq(%w[fallback name])
    Noir::RubyRequestExtractor.extract(source, collections, body_request: "req", body_stream: true).map(&.name).should eq(["name"])
    Noir::RubyRequestExtractor.extract(source, collections, body_request: "req").map(&.name).sort!.should eq(%w[fallback name])
  end

  cases = [
    {"keeps an EOF fallback reachable", "chunk = request.body.gets; if chunk; JSON.parse(chunk)[:name]; else; params[:fallback]; end", "json:name query:fallback"},
    {"keeps an until body reachable at EOF", "chunk = request.body.gets; until chunk; params[:fallback]; break; end", "query:fallback"},
    {"keeps a logical raw-body guard uncertain", "chunk = request.body.gets; if chunk && params; JSON.parse(chunk)[:name]; else; cookies[:fallback]; end", "cookie:fallback json:name"},
    {"preserves a guaranteed Rack input default", "io = request.body; io ||= other; JSON.parse(io.read)[:name]", "json:name"},
  ]
  cases.each do |name, source, expected|
    it name do
      Noir::RubyRequestExtractor.extract_rack(source).map { |param| "#{param.type}:#{param.name}" }.sort!.should eq(expected.split)
    end
  end

  it "keeps a missing WEBrick body fallback reachable" do
    source = "if req.body; JSON.parse(req.body)[:name]; else; req.query[:fallback]; end"
    params = Noir::RubyRequestExtractor.extract(source, {"req.query" => "query"}, body_request: "req")
    params.map { |param| "#{param.type}:#{param.name}" }.sort!.should eq(%w[json:name query:fallback])
  end
end
