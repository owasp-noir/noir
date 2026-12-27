require "spec"
require "../../../src/miniparsers/js_request_fields"

describe "JavaScript request field sources" do
  it "keeps comparison operands while skipping simple writes" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req.query.a = req.query.b; req.headers['x'] == 'v';
      req.cookies.lang === value; req.body.name /* local */ = data;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "b"}, {"header", "x"}, {"cookie", "lang"}])
  end

  it "distinguishes empty calls with comments from literal arguments" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const h = c.req.header( /* 요청 */ ); h.id;
      const q = c.req.query(''); q.fake;
      c.req.query( /* note */ ).page; c.req.header('key').fake;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"header", "id"}, {"query", "page"}, {"header", "key"}])
  end

  it "skips scalar readers with nested calls but retains argument reads" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const q = c.req.query(makeKey(req.query.key)); q.fake;
      const h = c.req.header( /* comment */ ); h.token;
      const p = c.req.param().id; p.fake;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "key"}, {"header", "token"}, {"path", "id"}])
  end
  it "rejects aliases of comparison and computed results" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const equal = req.query === data; equal.fake;
      const total = req.body + suffix; total.fake;
      const value = req.params ? local : other; value.fake;
      const fallback = req.query ?? {}; fallback.page;
      const headers = req.headers || {}; headers.token;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "page"}, {"header", "token"}])
  end
  it "rejects non-container results of reader expressions" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const has = c.req.query() != null; has.fake;
      const text = c.req.valid('json') + suffix; text.fake;
      const q = c.req.query() ?? {}; q.page;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "page"}])
  end
  it "checks copied aliases before promoting local values" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const q = req.query; const same = q === data;
      const text = q + suffix; const copy = q;
      same.fake; text.fake; copy.page;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "page"}])
  end
  it "follows parenthesized containers only through complete wrappers" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const q = ((req.query)); q.page;
      const h = (c.req.header()); h.token;
      const copy = (q); copy.term;
      const { id } = (req.params);
      const scalar = (req.query).user; scalar.fake;
      const combined = (req.query, local); combined.fake;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "page"}, {"header", "token"}, {"query", "term"}, {"path", "id"}, {"query", "user"}])
  end

  it "separates grouped receivers from call results" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const q = req.query; ((q)).term;
      transform(req.query).fake; wrap((q)).fake; cache.get(req.headers).fake;
      (req.headers)['x-id'];
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "term"}, {"header", "x-id"}])
  end

  it "reads Express signed cookies through aliases and patterns" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req.signedCookies.session; const jar = request.signedCookies;
      jar['lang']; const {signedCookies: {theme}} = req;
      delete req.signedCookies.removed; res.signedCookies.fake;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"cookie", "session"}, {"cookie", "lang"}, {"cookie", "theme"}])
  end

  it "reads singular Koa request header maps without treating Express methods as maps" do
    fields = Noir::JSRequestFields.new(<<-JS)
      ctx.request.header.token; const h = this.ctx.request.header; h['x-other'];
      req.header('accept'); req.header.fake; ctx.response.header.fake;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"header", "token"}, {"header", "x-other"}, {"header", "accept"}])
  end

  it "treats Koa header patterns as maps while excluding the response body" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const {header, body: response} = ctx; header.token; response.fake;
      const {header: h, body: input} = ctx.request; h.accept; input.name;
      const {header: method} = req; method.fake;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"header", "token"}, {"header", "accept"}, {"json", "name"}])
  end

  it "follows rest copies of input maps but not the entire request" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const {omit, ...q} = req.query; q.page;
      const {headers: {ignored, ...h}, ...rest} = req;
      h.token; rest.fake; rest.headers.fake;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "omit"}, {"query", "page"}, {"header", "ignored"}, {"header", "token"}])
  end

  it "follows TypeScript non-null map assertions without promoting scalar results" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req!.query!.page; const h = request.headers!; h!['x-id'];
      const scalar = req.query!.user; scalar.fake;
      const check = req.headers !== other; check.fake;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "page"}, {"header", "x-id"}, {"query", "user"}])
  end

  it "skips asserted writes and calls but retains inequality operands" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req.query.derived! = data; req.headers.save!();
      req.query.term != null; req.headers['token']! === other;
      req.query.count! += 1;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "term"}, {"header", "token"}, {"query", "count"}])
  end

  it "drops aliases overwritten by updates or compound assignments" do
    fields = Noir::JSRequestFields.new(<<-JS)
      let q = req.query; q++; q.fake;
      let h = req.headers; h += suffix; h.fake;
      let c = req.cookies; c &&= local; c.fake;
      let p = req.params; p ||= {}; p.id; p ??= {}; p.slug;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"path", "id"}, {"path", "slug"}])
  end

  it "follows Fastify raw headers without promoting unrelated raw properties" do
    fields = Noir::JSRequestFields.new(<<-JS)
      request.raw.headers.accept; const h = req.raw?.headers; h['x-id'];
      request.raw.body.fake; cache.raw.headers.fake; ctx.raw.headers.fake;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"header", "accept"}, {"header", "x-id"}])
  end

  it "tracks Oak search collections through aliases without treating methods as fields" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const params = ctx.request.url.searchParams;
      const copy = params; copy.get('term'); params?.getAll('tag'); params.has('visible');
      params.delete('fake'); params.size; const { get } = params;
      const scalar = ctx.request.url.searchParams.get('id'); scalar.fake;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "term"}, {"query", "tag"}, {"query", "visible"}, {"query", "id"}])
  end

  it "reads Fetch headers from Hono raw requests" do
    fields = Noir::JSRequestFields.new(<<-JS)
      c.req.raw.headers.get('x-token'); const h = c?.req?.raw?.headers;
      h.has('x-id'); h.set('x-generated', value); h.size; h.getAll('fake');
      cache.raw.headers.get('fake');
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"header", "x-token"}, {"header", "x-id"}])
  end

  it "reads JSON from raw Hono requests without matching scalar results" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const body = await c.req.raw.json(); body.name;
      const { value } = await c.req.raw.json();
      const other = await c.req.raw.text(); other.fake;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"json", "name"}, {"json", "value"}])
  end

  it "tracks Hono FormData methods but omits generated fields" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const form = await c.req.formData(); form.get('name'); form.getAll('files');
      const raw = await c.req.raw.formData(); raw.has('active');
      form.append('fake', value); form.local; form.delete('fake'); const {size} = raw;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"form", "name"}, {"form", "files"}, {"form", "active"}])
  end

  it "reads whole Hono cookie helpers and keeps keyed results scalar" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const jar = getCookie(c); jar.sid;
      const {theme} = getCookie?.(c); getCookie(c)['locale'];
      const scalar = getCookie(c, 'name'); scalar.fake;
      delete getCookie(c).derived; cache.getCookie(c).fake;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"cookie", "sid"}, {"cookie", "theme"}, {"cookie", "locale"}, {"cookie", "name"}])
  end

  it "takes signed cookie names from the third argument and skips secret values" do
    fields = Noir::JSRequestFields.new(<<-JS)
      await getSignedCookie(c, secret, 'sid');
      await getSignedCookie?.(c, config.key, 'theme');
      const jar = await getSignedCookie(c, 'demo'); jar.locale;
      const one = await getSignedCookie(c, secret, 'user'); one.fake;
      cache.getSignedCookie(c, key, 'fake');
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"cookie", "sid"}, {"cookie", "theme"}, {"cookie", "locale"}, {"cookie", "user"}])
  end

  it "allows grouped maps after expression keywords but not method calls" do
    fields = Noir::JSRequestFields.new(<<-JS)
      function read(){ return (req.query).term; }
      await (req.headers).token; cache.return(req.query).fake;
      delete (req.query).removed; delete (req.query).user.name;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "term"}, {"header", "token"}, {"query", "user"}])
  end

  it "retains default aliases and invalidates asserted overwrites" do
    fields = Noir::JSRequestFields.new(<<-JS)
      let h = req.headers; h! = local; h.fake;
      const { query: q = {} } = req; q.page;
      let c = req.cookies; c ||= {}; c.sid;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "page"}, {"cookie", "sid"}])
  end

  it "preserves distinct kinds when adjacent fields share spelling" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req.query.same; req.query.same; req.body.same; req.headers.same;
      req.cookies.same; req.params.same; req.query.same;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "same"}, {"json", "same"}, {"header", "same"}, {"cookie", "same"}, {"path", "same"}])
  end
end
