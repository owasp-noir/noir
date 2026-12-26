require "spec"
require "../../../src/miniparsers/js_request_fields"

private def js_reads(source : String)
  Noir::JSRequestFields.new(source).map { |field| {field.type, field.name} }
end

describe Noir::JSRequestFields do
  it "ignores examples, comments and regular expressions but visits template expressions" do
    js_reads(<<-JS).should eq([{"query", "page"}, {"header", "x-id"}])
      const text = '한글 req.body.fake'; /* req.params.debug */
      const re = /req.query.shadow/;
      // req.cookies.secret
      render(`req.query.skip ${req.query.page} ${req.get('x-id')}`);
      JS
  end

  it "requires an independent request receiver and complete property names" do
    js_reads(<<-JS).should eq([{"query", "$id"}, {"path", "user$id"}])
      otherreq.query.bad; cache.req.body.bad; cache . request.query.bad; $req.headers.bad;
      const { wrong } = req.queryString;
      req?.query?.$id; request . params . user$id;
      JS
  end

  it "ignores deletes and writes, keeping equality, compound assignment and RHS reads" do
    js_reads(<<-JS).should eq([{"query", "src"}, {"cookie", "lang"}, {"header", "accept"}])
      delete req . query?.['old'];
      req.headers['overwrite'] = req.query.src;
      req.cookies.lang ||= 'en';
      req.headers.accept === 'text';
      JS
  end

  it "skips methods, optional calls and body length" do
    js_reads("req.query.hasOwnProperty('page'); req.body.length; req.params.f?.(); req.body.map(fn); req.query.length")
      .should eq([{"query", "length"}])
  end

  it "recognizes static bracket templates and skips interpolation and concatenation" do
    js_reads("req.query?.[`sort-by`]; req.query[`sort-${id}`]; req.cookies['a' + suffix]; req.get(`x-id`)")
      .should eq([{"query", "sort-by"}, {"header", "x-id"}])
  end

  it "keeps the unresolved flag for symbolic header and cookie names" do
    reads = Noir::JSRequestFields.new("req.headers[H]; getCookie(c, SID); req.cookies['SID']; req.query[key]")
    reads.map { |f| {f.name, f.unresolved} }.should eq([{"H", true}, {"SID", true}, {"SID", false}])
  end

  it "splits nested patterns and defaults without promoting rest bindings" do
    js_reads(<<-JS).should eq([{"json", "user"}, {"json", "sort"}, {"json", "list"}, {"json", "x:y,z"}, {"json", "q"}])
      const { user: { id }, sort = 'a,b', list = pick(1, [2, 3]), 'x:y,z': label, ['q']: name, ...rest } = req.body;
      JS
  end

  it "only destructures direct request properties and whole aliases" do
    js_reads(<<-JS).should eq([{"query", "filter"}, {"query", "limit"}, {"query", "sort"}])
      const { q } = req.query.filter;
      const fields = req.query ?? {};
      const { sub } = fields?.limit;
      const { sort: order } = fields;
      JS
  end

  it "tracks local reads from the declaration through a reassignment" do
    js_reads(<<-JS).should eq([{"query", "live"}, {"query", "other"}])
      q.before;
      let q: Query = request.query;
      delete q.hidden; q.internal = 2;
      q.live; const copy = q;
      q = other; q.after; copy['other'];
      JS
  end

  it "keeps signature keys distinct from response object literals and nested keys" do
    js_reads(<<-JS).should eq([{"json", "query"}, {"json", "profile"}, {"header", "x-id"}])
      ({ body: { query, profile: { id } }, headers: h }: Request, res: Response) => {
        res.json({ query: { ignored }, h: h['x-id'], local: query.local });
      }
      JS
  end

  it "handles named functions and request aliases with defaults" do
    js_reads("function handler({query: q = {}}, res) { const {cookies: jar} = req; res.send(q.page + jar.sid); }")
      .should eq([{"query", "page"}, {"cookie", "sid"}])
  end

  it "handles Koa request containers and skips the response body" do
    js_reads(<<-JS).should eq([{"json", "name"}, {"query", "page"}, {"header", "x-key"}, {"cookie", "lang"}])
      const out = ctx.body; out.fake; ctx.body.result;
      ctx.request.body?.name; ctx?.query.page; ctx.header['x-key']; ctx.cookies.get('lang');
      JS
  end

  it "distinguishes Hono single keys from whole readers and retains form fields" do
    js_reads(<<-JS).should eq([{"query", "id"}, {"query", "page"}, {"form", "file"}, {"json", "user"}])
      const one = c.req.query('id'); one.length;
      const query = c.req.query(); query.page;
      const form = await c.req.parseBody({ all: true }); form.file;
      const { user: { name } } = await c.req.json<User>();
      JS
  end

  it "matches Oak search params and JSON, including presence checks" do
    js_reads(<<-JS).should eq([{"query", "tag"}, {"query", "q"}, {"json", "id"}])
      ctx.request.url.searchParams.getAll('tag'); ctx.request.url.searchParams.has('q');
      const { id } = await ctx.request.body.json();
      JS
  end

  it "does not let unfinished patterns consume following reads" do
    js_reads("const { invalid = ; req.query.ok").should eq([{"query", "ok"}])
  end

  it "keeps non-ASCII keys intact after spread and optional chaining" do
    js_reads("send(...req.query.항목, request?.body?.경로, req.headers['x-토큰']);")
      .should eq([{"query", "항목"}, {"json", "경로"}, {"header", "x-토큰"}])
  end

  it "does not read Koa response aliases from context destructuring" do
    js_reads("const {body: output, query: input} = ctx; output.title; input.page;")
      .should eq([{"query", "page"}])
  end

  it "retains reads in a typed exported handler" do
    js_reads("export const handler = async ({ params: p, query }: Request): Result => [p.id, query.q]")
      .should eq([{"path", "id"}, {"query", "q"}])
  end

  it "tracks defaults that read from another request field" do
    js_reads("const { lang = req.cookies.lang } = req.query;")
      .should eq([{"query", "lang"}, {"cookie", "lang"}])
  end

  it "skips dynamic computed bindings, nested response objects and response properties" do
    js_reads("const {[key]: value} = req.query; res.json({ body: { title }, query: { term } }); ctx.body.note;").should be_empty
  end

  it "preserves Egg controller context reads without accepting arbitrary dotted receivers" do
    js_reads(<<-JS).should eq([{"header", "x-admin-token"}, {"path", "id"}, {"json", "name"}])
      this.ctx.get('x-admin-token'); this.ctx.params.id;
      const { name } = this.ctx.request.body;
      const { ignored } = this.ctx.body;
      cache.ctx.get('x-cache'); cache.req.query.intercepted;
      JS
  end

  it "reads Koa header properties in the same handler as a body pattern" do
    js_reads("const { username } = ctx.request.body; const auth = ctx.headers.authorization;")
      .should eq([{"json", "username"}, {"header", "authorization"}])
  end
end

describe Noir::JSRequestFields do
  it "reads static bracket containers and aliases with comments and optional chaining" do
    js_reads(<<-JS).should eq([{"query", "page"}, {"header", "x-id"}, {"cookie", "sid"}, {"query", "sort"}, {"query", "term"}])
      const { page } = req[/* 검색 */ 'query'];
      const h = request?.[`headers`];
      h?.[/* trace */ 'x-id']; req['cookies'].sid;
      req.query[/* order */ 'sort' /* asc */]; req?.['query']?.term;
      JS
  end

  it "keeps bracket calls and writes out of fields and rejects partial or dynamic sources" do
    js_reads(<<-JS).should eq([{"query", "real"}, {"query", "nested"}, {"header", "x-token"}])
      req.query['hasOwnProperty']('name'); req['body']['map']?.(fn); req.query['temp'] = 1;
      req.query['real'] === 1;
      const { fake } = req['query'].nested;
      const { wrong } = req[dynamic]; req[`qu${suffix}`].missing;
      ctx['body'].out; ctx['headers']['get']('x-token');
      JS
  end
end
