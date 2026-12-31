require "spec"
require "../../../src/miniparsers/js_request_fields"

private def hardened_js_reads(source : String)
  Noir::JSRequestFields.new(source).map { |field| {field.type, field.name} }
end

describe "JavaScript request field syntax" do
  it "keeps Unicode spaces from turning nested receivers into roots or hiding grouped reads" do
    hardened_js_reads("cache.\u00a0req.query.fake; cache.\u3000ctx.query.fake; req.query.real;")
      .should eq([{"query", "real"}])
    hardened_js_reads("(\u00a0req.query\u00a0).term; transform(\u00a0req.query).fake;")
      .should eq([{"query", "term"}])
  end

  it "accepts ECMAScript exceptional identifier characters and excludes pattern syntax" do
    hardened_js_reads("req.query.℘; req.query.℮; req.query.a·b; req.query.ⸯbad;")
      .should eq([{"query", "℘"}, {"query", "℮"}, {"query", "a·b"}])
  end

  it "retains ordered Hono reader fields while sharing reader property names" do
    hardened_js_reads("c.req.query('q'); c.req.queries('tags'); c.req.header('x-id'); c.req.param('id'); c.req.valid('json').title;")
      .should eq([{"query", "q"}, {"query", "tags"}, {"header", "x-id"}, {"path", "id"}, {"json", "title"}])
  end

  it "shares repeated signed cookie and raw header groups without changing kinds" do
    hardened_js_reads("req.signedCookies.sid; req.signedCookies.sid; req.raw.headers['x-id']; ctx.request.query.page;")
      .should eq([{"cookie", "sid"}, {"header", "x-id"}, {"query", "page"}])
  end

  it "preserves UTF-8 offsets through marker searches and comment masking" do
    text = "한글" * 500
    hardened_js_reads("/* #{text} */ req.query.이름; '#{text}'; req.headers['x-토큰'];")
      .should eq([{"query", "이름"}, {"header", "x-토큰"}])
  end

  it "keeps comment-like literals and comments from changing request evidence" do
    hardened_js_reads(%q(const url = 'https://host/req.query.fake'; /* req.body.noise */ req.query.real;))
      .should eq([{"query", "real"}])
    hardened_js_reads("req.query.first; // req.query.fake\nreq.query.last;")
      .should eq([{"query", "first"}, {"query", "last"}])
  end

  it "keeps marker-free and mixed literal handlers equivalent at large sizes" do
    noise = "work(value.field);" * 500
    hardened_js_reads("#{noise} req.query.real;").should eq([{"query", "real"}])
    hardened_js_reads("'req.query.fake'; /req.query.noise/; `text ${req.query.live}`; req.query.real;")
      .should eq([{"query", "live"}, {"query", "real"}])
  end

  it "handles every ECMAScript Unicode separator around reads and deletes" do
    spaces = ["\u1680", "\u2000", "\u200a", "\u2028", "\u2029", "\u202f", "\u205f", "\u3000"]
    spaces.each do |space|
      hardened_js_reads("delete#{space}req.query.removed; req#{space}.query#{space}.real;")
        .should eq([{"query", "real"}])
    end
  end

  it "accepts nonbreaking spaces and byte order marks between request syntax tokens" do
    ["\u00a0", "\ufeff"].each do |space|
      hardened_js_reads("req#{space}.#{space}query#{space}.#{space}term; req.headers[#{space}'x-id'#{space}];")
        .should eq([{"query", "term"}, {"header", "x-id"}])
    end
  end

  it "unwraps grouped numeric keys and const assertions without evaluating expressions" do
    hardened_js_reads("req.query[((0))]; req.body[(12 as const)]; req.query[(1, 2)]; req.query[(1) + 2];")
      .should eq([{"query", "0"}, {"json", "12"}])
  end

  it "reads canonical safe integer bracket keys without guessing numeric expressions" do
    hardened_js_reads("req.query[0]; req.body[12]; req.query[9007199254740993]; req.query[1 + 1]; req.query[01]; req.query[1.5];")
      .should eq([{"query", "0"}, {"json", "12"}])
  end

  it "validates Unicode property identifiers without accepting emoji or combining starts" do
    hardened_js_reads("req.query.이름; req.query.prénom; req.query.🚀; req.query.́bad;")
      .should eq([{"query", "이름"}, {"query", "prénom"}])
  end

  it "requires a valid identifier start after dotted request properties" do
    hardened_js_reads("req.query.123; req.query.real; req.body.$title;")
      .should eq([{"query", "real"}, {"json", "$title"}])
  end

  it "handles deep delete wrappers and nested delete expressions without repeated rescans" do
    wrappers = "(" * 2000
    closes = ")" * 2000
    deletes = "delete (" * 2000
    hardened_js_reads("delete #{wrappers}req.query.removed#{closes};").should be_empty
    hardened_js_reads("#{deletes}req.query.removed#{closes};").should be_empty
    hardened_js_reads("delete (delete (req.query.removed) + req.query.value);")
      .should eq([{"query", "value"}])
  end

  it "retains evaluated delete operands and intermediate containers" do
    hardened_js_reads(<<-JS).should eq([{"query", "first"}, {"query", "second"}, {"query", "left"}, {"query", "right"}, {"query", "user"}, {"query", "profile"}, {"query", "nested"}])
      delete (req.query.first + req.query.second);
      delete ((req.query.left, req.query.right));
      delete req.query.user.name;
      delete (req.query.profile).name;
      delete (c.req.query().nested).name;
      delete ((req.query.removed));
      JS
  end

  it "deduplicates reads in source order without merging input kinds or unresolved keys" do
    source = (0...32).map { |index| "req.query.key#{index};" }.join
    source += "req.query.key0; req.query.key31; req.headers[KEY]; req.headers['KEY']; req.query.KEY;"
    fields = Noir::JSRequestFields.new(source).to_a
    fields.first(32).map(&.name).should eq((0...32).map { |index| "key#{index}" })
    fields.last(3).map { |field| {field.type, field.name, field.unresolved} }
      .should eq([{"header", "KEY", true}, {"header", "KEY", false}, {"query", "KEY", false}])
    fields.size.should eq(35)
    hardened_js_reads("req.query.page;" * 100).should eq([{"query", "page"}])
  end

  it "keeps small and larger alias tables exact around unrelated receivers" do
    declarations = (1..8).map { |index| "const q#{index} = req.query;" }.join
    hardened_js_reads("#{declarations} q8.last; q1.first; q12.fake; cache.value;")
      .should eq([{"query", "last"}, {"query", "first"}])
    hardened_js_reads("const q = req.query; cache.value; q.page; query.fake; q = other; q.fake;")
      .should eq([{"query", "page"}])
  end

  it "reads fields directly from synchronous whole Hono readers" do
    hardened_js_reads(<<-JS).should eq([{"query", "page"}, {"query", "tags"}, {"header", "x-id"}, {"path", "id"}, {"query", "names"}, {"query", "scalar"}])
      c.req.query().page; c.req.queries().tags; c.req.header()['x-id']; c.req.param().id;
      const values = c.req.queries(); values.names;
      delete c.req.query().removed; c.req.query().derived = 1;
      req.get().fake; c.req.query('scalar').toUpperCase();
      JS
  end

  it "keeps static cookie keys when calls have options or an optional helper" do
    hardened_js_reads(<<-JS).should eq([{"cookie", "session"}, {"cookie", "locale"}])
      ctx.cookies.get('session', { signed: true }); getCookie?.(c, 'locale');
      ctx.cookies.get('prefix' + suffix, options); getCookie(c, dynamic());
      req.query['not-a-key', expression];
      JS
  end

  it "reads optional Oak URL query accessors and skips other URL operations" do
    hardened_js_reads(<<-JS).should eq([{"query", "term"}, {"query", "tags"}, {"query", "preview"}])
      ctx?.request?.url?.searchParams?.get?.('term');
      ctx.request['url']['searchParams'].getAll('tags');
      ctx . request . url . searchParams . has('preview');
      cache.request.url.searchParams.get('fake'); ctx.request.url.searchParams.delete('removed');
      JS
  end

  it "follows Oak JSON readers with optional and bracket properties" do
    hardened_js_reads(<<-JS).should eq([{"json", "title"}, {"json", "name"}])
      const data = await ctx?.request?.body?.json?.(); data.title;
      const { name } = await ctx['request']['body']['json']();
      const other = cache.request.body.json(); other.fake;
      const scalar = ctx.request.body.json().value; scalar.fake;
      JS
  end

  it "reads validated Hono inputs without guessing dynamic targets or scalar aliases" do
    hardened_js_reads(<<-JS).should eq([{"query", "page"}, {"json", "name"}, {"form", "upload"}, {"header", "x-id"}, {"query", "single"}])
      const query = c.req.valid('query'); query.page;
      const { name } = c.req.valid('json');
      c.req.valid('form').upload; c.req.valid('header')['x-id'];
      const unknown = c.req.valid(target); unknown.fake;
      const scalar = c.req.valid('query').single; scalar.fake;
      JS
  end

  it "tracks whole Hono readers with optional access and keeps scalar reads separate" do
    hardened_js_reads(<<-JS).should eq([{"query", "page"}, {"header", "x-id"}, {"path", "id"}, {"query", "one"}, {"query", "nested"}])
      const q = c?.req?.query(); q.page;
      const h = c['req'].header?.(); h['x-id'];
      const p = c.req.param(); p.id;
      const one = c.req.query('one'); one.fake;
      const nested = c.req.query().nested; nested.fake;
      JS
  end

  it "reads static bracket Hono accessors without accepting dynamic context members" do
    hardened_js_reads(<<-JS).should eq([{"query", "page"}, {"header", "x-id"}, {"path", "id"}])
      c['req']['query']('page'); c?.[`req`]?.header('x-id'); c.req?.['param']?.('id');
      c[dynamic].query('fake'); c[`re${suffix}`].query('fake');
      JS
  end

  it "skips parenthesized deletes while retaining computed index reads" do
    hardened_js_reads(<<-JS).should eq([{"query", "key"}, {"query", "real"}])
      delete ((req.query.removed));
      delete (req.query[req.query.key]);
      req.query.real;
      JS
  end
end
