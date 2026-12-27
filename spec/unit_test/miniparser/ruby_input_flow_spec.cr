require "spec"
require "../../../src/miniparsers/ruby_request_extractor"

describe "Ruby input flow" do
  cases = [
    {"explicit", "params()[:page]; self.params[:sort]; params[:control]", "query:control query:page query:sort"},
    {"request-getter", "JSON.parse(request().body.read)[\"user\"]", "json:user"},
    {"self-request", "JSON.parse(self.request.body.read)[\"id\"]", "json:id"},
    {"shadow", "[{local: 1}].each { |params| params[:local]; self.params[:real]; params().fetch(:also_real, nil) }; params[:control]", "query:also_real query:control query:real"},
    {"skip-default", "fields = params; fields ||= cookies[:unused]; fields[:real]", "query:real"},
    {"side-effects", "fields = params; saved = fields; fields ||= (saved = {}); saved[:real]", "query:real"},
    {"truthy", "fields = params; fields &&= cookies; fields[:sid]", "cookie:sid"},
    {"chain", "a = b = params; a[:one]; b[:two]", "query:one query:two"},
    {"array", "fields, jar = [params, cookies]; fields[:page]; jar[:sid]", "cookie:sid query:page"},
    {"pattern", "case {params: {local: 1}}; in {params:}; params[:local]; end", ""},
    {"default", "item = nil; item ||= (params); item[:page]", "query:page"},
    {"or", "fields = params; fields || cookies[:unused]; fields[:real]", "query:real"},
    {"proc", "params = {}; params[:local]; params()[:real]", "query:real"},
    {"request-query", "request.params[:key]; request.cookies['sid']; request.env['HTTP_X_TEST']", "cookie:sid header:X-Test query:key"},
    {"json-reassignment", "raw = request.body.read; data = JSON.parse(raw); data &&= JSON.parse(raw); data&.[](\"name\")", "json:name"},
    {"safe-nav", "item = params; item&.fetch(:key, nil)", "query:key"},
    {"pattern-var", "{params: {}} => {params:}; params[:unrelated]", ""},
    {"direct-default", "params ||= cookies; params[:sid]", "cookie:sid"},
    {"short-input", "source = params; saved = source; source || (saved = {}); saved[:page]", "query:page"},
    {"alias-chain", "h = params; h = h; h.fetch(:id, nil)", "query:id"},
    {"json-and", "data = params; data &&= JSON.parse(request.body.read); data['name']", "json:name"},
    {"json-skip", "io = request.body; fields = params; fields ||= (io = nil); JSON.parse(io.read)['title']", "json:title"},
    {"json-or", "io = request.body; fields = params; fields || (io = nil); JSON.parse(io.read)['title']", "json:title"},
    {"local-shadow", "params = cookies; params[:sid]; self.params[:page]", "cookie:sid query:page"},
    {"request-copies", "incoming = request; incoming.env['HTTP_X_FOO']; request = nil; incoming.env['HTTP_X_BAR']", "header:X-Bar header:X-Foo"},
    {"negative", "map = {}; map[:unrelated]", ""},
    {"equal nested paths", "if a; if b; f = params; else; f = params; end; else; f = params; end; f[:page]", "query:page"},
    {"unequal nested paths", "f = params; if a; if b; f = cookies; end; end; f[:ghost]", ""},
    {"first write rollback", "f = params; if a; f = cookies; f = {}; else; f[:read]; end; f[:ghost]", "query:read"},
    {"missing case arm", "f = params; case a; when 1; f = cookies; when 2; noop; else; f = cookies; end; f[:ghost]", ""},
    {"unmodified case arm", "f = params; case x; when 0; nil; when 1; f = cookies; else; nil; end; f[:ghost]", ""},
    {"request alias rollback", "r = request; if a; r = other; else; r.env[\"HTTP_X_OK\"]; end; r.params[:ghost]", "header:X-Ok"},
    {"matching request aliases", "if a; r = request; else; r = self.request; end; r.cookies[:sid]", "cookie:sid"},
    {"parameter rollback", "r = request; rows.each { |r| r.params[:ghost] }; r.params[:ok]", "query:ok"},
    {"unknown fallback effects", "f = external; f ||= (g = params); g[:ghost]; f[:ghost]", ""},
    {"unknown fallback reads", "f = external; f ||= cookies[:sid]; f[:ghost]", "cookie:sid"},
    {"false and", "f = nil; f &&= cookies[:unused]; f ||= params; f[:read]", "query:read"},
    {"unassigned and", "f &&= cookies[:unused]; f ||= params; f[:read]", "query:read"},
    {"short-circuit operators", "f = params; f or cookies[:ghost]; f and cookies[:sid]; false && params[:ghost]", "cookie:sid"},
    {"JSON may be false", "data = JSON.parse(request.body.read); data ||= params; data[:ghost]", ""},
    {"nested captures", "case obj; in {row: {x: params}, **cookies} if params[:ghost]; cookies[:fake]; self.params[:real]; end", "query:real"},
    {"array captures", "case obj; in [request, *params]; params[:local]; request.env[\"HTTP_FAKE\"]; end", ""},
    {"pinned names", "f = params; case row; in [^f]; f[:real]; end", "query:real"},
    {"test pattern", "row in [params]; params[:ghost]", ""},
    {"pattern expression", "params[:real] => {params:}; params[:ghost]", "query:real"},
    {"unknown splat", "f, g = [*xs, params]; g[:ghost]", ""},
    {"getter argument exclusions", "params(1)[:ghost]; self.params(1)[:ghost]; other.params[:ghost]; request(1).params[:ghost]", ""},
    {"method vs alias", "q = params; q()[:ghost]; self.q[:ghost]; q[:ok]", "query:ok"},
    {"literal default", "f = 1; f ||= cookies[:ghost]", ""},
    {"literal and", "f = true; f &&= params; f[:page]", "query:page"},
    {"initial local and", "params &&= cookies; params[:ghost]; self.params[:real]", "query:real"},
    {"wrapped chain", "a = (b = params); a[:one]; b[:two]", "query:one query:two"},
    {"short-circuit assignment", "f = params; f && (g = cookies); g[:sid]", "cookie:sid"},
    {"indexed default effects", "params[:counter] ||= (g = cookies); g[:ghost]", "query:counter"},
    {"literal or", "f = true; f || cookies[:ghost]", ""},
    {"hash fallback", "f = {}; f ||= cookies[:ghost]", ""},
    {"string side effects", "f = \"\#{params[:page]}\"; f ||= cookies[:ghost]", "query:page"},
    {"indexed write", "params[:counter] ||= cookies[:sid]", "cookie:sid query:counter"},
  ]

  cases.each do |name, source, expected|
    it name do
      fields = Noir::RubyRequestExtractor.extract_rack(source)
      fields.map { |field| "#{field.type}:#{field.name}" }.sort!.should eq(expected.split)
    end
  end

  it "matches native Ruby node names for normal and malformed syntax" do
    ["case x; in {a:}; a; end", "f = params; f&.[](:id)", "def ]"].each do |source|
      Noir::TreeSitter.parse_ruby(source) do |root|
        Noir::TreeSitter.walk(root) do |node|
          Noir::TreeSitter.ruby_node_type(node).should eq(Noir::TreeSitter.node_type(node))
        end
      end
    end
  end

  it "isolates explicit helpers from custom request variables" do
    source = "req().query[:fake]; self.req.query[:fake]; req.query[:real]"
    Noir::RubyRequestExtractor.extract(source, {"req.query" => "query"}).map(&.name).should eq(["real"])
  end

  it "keeps explicit methods visible when a handler argument hides the bare name" do
    source = "request.params[:ghost]; params[:ghost]; params()[:page]; self.request.cookies[:sid]"
    Noir::RubyRequestExtractor.extract_rack(source, %w[request params]).map(&.name).should eq(%w[page sid])
  end

  it "preserves unrelated locals across many read-only and writing branches" do
    source = String.build do |io|
      io << "unused ||= other\n"
      1_000.times { |i| io << "local_#{i} = #{i}\n" }
      io << "saved = request\n"
      1_000.times { io << "work if flag\n" }
      100.times { io << "saved = request if flag\n" }
      io << "local_900 ||= cookies; local_900[:ghost]; saved.params[:page]"
    end
    Noir::RubyRequestExtractor.extract_rack(source).map(&.name).should eq(["page"])
  end
end
