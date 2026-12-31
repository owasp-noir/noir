require "spec"
require "../../../src/miniparsers/js_request_fields"

private def js_key_reads(source : String)
  Noir::JSRequestFields.new(source).map { |field| {field.type, field.name} }
end

describe "JavaScript request keys" do
  it "removes Unicode continuations in keys without merging adjacent reads" do
    ["\u2028", "\u2029"].each do |ending|
      js_key_reads("req.query['first\\#{ending}name']; req.headers['x-id'];")
        .should eq([{"query", "firstname"}, {"header", "x-id"}])
    end
  end

  it "keeps identity escapes distinct from reserved numeric and control escapes" do
    js_key_reads(%q(req.query['\q']; req.headers['x-\z']; req.body['\8']; req.body['\v'];))
      .should eq([{"query", "q"}, {"header", "x-z"}])
  end

  it "shares static literal decoding while retaining request key control restrictions" do
    js_key_reads(%q(req.query['\qterm']; req.body['\n']; req.headers['x-\uD83D\uDE80'];))
      .should eq([{"query", "qterm"}, {"header", "x-🚀"}])
  end
  it "requires exact literal validation targets" do
    js_key_reads(<<-JS).should eq([{"query", "term"}, {"cookie", "sid"}, {"form", "file"}])
      c.req.valid('query').term; c.req.valid("cookie").sid;
      c.req.valid(`form`).file; c.req.valid('json' + kind).fake;
      JS
  end

  it "retains quoted delimiters but rejects multiline string fragments" do
    js_key_reads(<<-JS).should eq([{"query", "a]b"}, {"json", "title,slug"}, {"json", "ok"}])
      req['query']['a]b']; req.query['a]b']; req.body['title,slug'];
      req.query['not
      a-key']; req.body['ok'];
      JS
  end

  it "keeps repeated call keys distinct across input types" do
    js_key_reads(<<-JS).should eq([{"header", "x-tag"}, {"cookie", "x-tag"}, {"query", "x-tag"}])
      req.get('x-tag'); req.get('x-tag'); getCookie(c, 'x-tag');
      c.req.query('x-tag'); req.get('x-tag' + suffix); req.get(123);
      JS
  end

  it "does not label primitive arguments or receivers as symbolic keys" do
    js_key_reads(<<-JS).should eq([{"header", "true"}, {"header", "KEY"}])
      req.headers[true]; req.cookies[null]; req.get(undefined);
      getCookie(c, false); req.get(this); req.headers['true']; req.get(KEY);
      JS
  end

  it "retains Unicode symbolic keys and their resolution state" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req.headers[헤더]; req.get(鍵); getCookie(c, 이름);
      req.headers['헤더']; req.headers[🚲];
      JS
    fields.map(&.unresolved).should eq([true, true, true, false])
    fields.map { |field| {field.type, field.name} }.should eq([{"header", "헤더"}, {"header", "鍵"}, {"cookie", "이름"}, {"header", "헤더"}])
  end

  it "ignores asserted symbolic writes and calls while retaining comparisons" do
    js_key_reads(<<-JS).should eq([{"header", "CHECK"}, {"cookie", "READ"}])
      req.headers[OUT]! = value; req.cookies[FN]!();
      req.headers[CHECK]! === value; req.cookies[READ]!.trim();
      JS
  end

  it "allows a trailing comma on a single validation argument" do
    js_key_reads(<<-JS).should eq([{"form", "item"}, {"query", "term"}])
      c.req.valid('form', /* keep */).item;
      const q = c.req.valid('query',); q.term;
      c.req.valid('cookie', other).fake;
      JS
  end

  it "decodes escaped quotes without losing adjacent UTF-8 bytes" do
    js_key_reads(<<-JS).should eq([{"query", "user's"}, {"header", "x/tag"}, {"json", "한'글"}])
      req.query['user\\'s']; req.get('x\\/tag'); req.body['한\\'글'];
      req.query['user\\'s' + suffix];
      JS
  end

  it "keeps escaped template punctuation but rejects live substitutions" do
    js_key_reads(<<-JS).should eq([{"path", "a`b"}, {"header", "x-${id}"}])
      req.params[`a\\`b`]; req.get(`x-\\${id}`); req.query[`\\`${id}`];
      JS
  end

  it "removes line continuations from string keys" do
    js_key_reads(<<-JS).should eq([{"query", "firstname"}, {"header", "x-id"}])
      req.query['first\\
      name']; req.get('x-\\
      id');
      JS
  end

  it "decodes hexadecimal units and skips incomplete or control escapes" do
    js_key_reads(<<-'JS').should eq([{"header", "x-id"}, {"query", "café"}, {"query", "term"}])
      req.get('x\x2Did'); req.query['\x63\x61\x66\xe9']; req['qu\x65ry'].term;
      req.get('x\x0d'); req.body['bad\xZZ']; req.params['\xA'];
      JS
  end

  it "decodes fixed width Unicode across request groups and readers" do
    js_key_reads(<<-'JS').should eq([{"query", "항목"}, {"json", "user"}, {"header", "x-é"}])
      req['\u0071uery']['\uD56D\uBAA9']; c.req.valid('j\u0073on').user;
      req.headers['x-\u00e9']; req.body['\uD800']; req.get('\uDFFF');
      JS
  end

  it "combines surrogate pairs and rejects broken pairs" do
    js_key_reads(<<-'JS').should eq([{"json", "go🚀"}])
      req.body['go\uD83D\uDE80']; req.query['\ud800\u0041'];
      req.headers['a\udc00']; req.params['\ud83d'];
      JS
  end

  it "bounds braced Unicode escapes before converting to a character" do
    js_key_reads(<<-'JS').should eq([{"query", "🚀"}, {"header", "x-a"}])
      req.query['\u{1f680}']; req.get('x-\u{000000061}');
      req.query['\u{110000}']; req.body['\u{FFFFFFFF}']; req.body['\u{}'];
      req.query['\u{d800}']; req.get('x-\u{ab');
      JS
  end

  it "treats raw and escaped control characters consistently" do
    js_key_reads(<<-'JS').should eq([{"query", "ok"}])
      req.get('bad	key'); req.body['bad\x09key']; req.query['ok'];
      JS
  end

  it "unwraps grouped literal properties and container keys" do
    js_key_reads(<<-JS).should eq([{"query", "page"}, {"json", "title"}])
      req[(('query'))][('page')]; req.body?.[( /* label */ 'title' )];
      req.query[('ignore', other)]; req.body[('prefix') + name];
      JS
  end

  it "requires closed literal arguments before accepting grouped readers" do
    js_key_reads(<<-JS).should eq([{"header", "x-tag"}, {"form", "title"}, {"cookie", "sid"}])
      req.get((('x-tag'))); c.req.valid(('form')).title;
      getCookie(c, ('sid')); req.get(('bad' + suffix)); req.get(fn('fake'));
      JS
  end

  it "understands TypeScript literal const assertions inside key expressions" do
    js_key_reads(<<-JS).should eq([{"query", "page"}, {"header", "x-id"}, {"json", "name"}])
      req.query['page' as const]; req.get(('x-id' as const));
      c.req.valid('json' as const).name; req.headers['x' as constant];
      req.params['user' as const + suffix];
      JS
  end

  it "shares key decoding with computed and quoted destructuring" do
    js_key_reads(<<-'JS').should eq([{"query", "sort-by"}, {"query", "user's"}, {"query", "q"}, {"json", "title"}])
      const { [`sort-by`]: order, 'user\'s': user, [("q" as const)]: term } = req.query;
      const { ['\u0062ody']: { title } } = req;
      const { [`x-${suffix}`]: bad, ['part' + key]: other } = req.headers;
      JS
  end

  it "tracks non-ASCII binding keys and combining marks" do
    js_key_reads(<<-JS).should eq([{"json", "이름"}, {"json", "도시"}, {"json", "prénom"}, {"json", "$値"}, {"json", "2"}])
      const { 이름, 도시: city, prénom, $値 = 1, 2: two } = req.body;
      const { [동적]: skip } = req.query;
      JS
  end

  it "binds renamed Unicode request groups in signatures and declarations" do
    js_key_reads(<<-JS).should eq([{"query", "page"}, {"json", "제목"}, {"header", "accept"}])
      ({query: 검색, body: 내용}) => {
        const { headers: 헤더 } = req;
        return [검색.page, 내용.제목, 헤더.accept];
      }
      JS
  end

  it "keeps Unicode object rest aliases local to the source map" do
    js_key_reads(<<-JS).should eq([{"query", "page"}, {"query", "sort"}, {"json", "name"}, {"json", "title"}])
      const { page, ...나머지 } = req.query;
      나머지.sort; const { name, ...残り } = req.body; 残り.title;
      JS
  end

  it "tracks local Unicode request maps through reassignment" do
    js_key_reads(<<-JS).should eq([{"query", "이름"}, {"json", "title"}])
      let 검색 = req.query; 검색.이름; 검색 = other; 검색.fake;
      const 요청: Body = req.body; 요청.title;
      JS
  end

  it "copies complete Unicode aliases without matching prefixes" do
    js_key_reads(<<-JS).should eq([{"query", "limit"}, {"query", "page"}, {"query", "id"}])
      const 원본 = req.query; const copy = (원본); copy.limit;
      const { page } = 원본; const bad = 원본값; bad.fake;
      const scalar = 원본.id; scalar.fake;
      JS
  end

  it "keeps awaited and typed initializers separate from await prefixes" do
    js_key_reads(<<-JS).should eq([{"json", "user"}, {"json", "title"}])
      const term = awaitable.query; term.fake;
      const data = await c.req.json(); data.user;
      const input: Data = await c.req.json(); input.title;
      JS
  end

  it "keeps signatures with leading comments and spaced object patterns" do
    js_key_reads(<<-JS).should eq([{"json", "title"}])
      /* docs */ export default async function handler( /* arg */ { body: data }) {
        return data.title;
      }
      JS
  end

  it "avoids treating spread defaults as rest names" do
    js_key_reads(<<-JS).should eq([{"query", "limit"}, {"query", "page"}, {"json", "title"}])
      const { query, body: data } = req;
      const { limit = fn(...args), ...other } = query;
      other.page; data.title; args.fake;
      JS
  end

  it "unwraps awaited readers inside typed and nested parentheses" do
    js_key_reads(<<-JS).should eq([{"json", "name"}, {"form", "file"}, {"json", "title"}])
      const data: Data = (await c.req.json()); data.name;
      const form = await(c.req.formData()); form.get('file');
      const { title } = ((await ctx.request.body.json()));
      const scalar = (await c.req.json()).value; scalar.fake;
      JS
  end

  it "identifies complete request roots with bracketed controller contexts" do
    js_key_reads(<<-JS).should eq([{"query", "term"}, {"json", "title"}])
      const q = this['ctx'].query; q.term;
      const { title } = this?.['ctx'].request.body;
      const { query: bad } = req값; bad.fake;
      const { body: other } = request$; other.fake;
      JS
  end

  it "distinguishes context and reader roots with common prefixes" do
    js_key_reads(<<-JS).should eq([{"json", "real"}, {"json", "item"}])
      const data = await ctx.request.body.json(); data.real;
      const other = await ctxExtra.request.body.json(); other.fake;
      const input = await custom.req.json(); input.item;
      JS
  end

  it "compares complete Hono receiver properties including bracket escapes" do
    js_key_reads(<<-'JS').should eq([{"query", "page"}, {"header", "x-app"}])
      other.response.query('ignored'); other.reqExtra.query('ignored');
      custom['\u0072eq'].query('page'); custom.req.header('x-app');
      JS
  end

  it "does not recurse through deeply grouped keys or accept partial groups" do
    opens = "(" * 2000
    closes = ")" * 2000
    js_key_reads("req.query[#{opens}'page'#{closes}]; req.body[#{opens}'bad'];")
      .should eq([{"query", "page"}])
  end

  it "consumes long leading zero runs without overflowing code points" do
    zeros = "0" * 10000
    js_key_reads("req.query['\\u{#{zeros}61}']; req.query['\\u{#{zeros}110000}'];")
      .should eq([{"query", "a"}])
  end

  it "keeps accessor names distinct from similarly named properties" do
    js_key_reads(<<-JS).should eq([{"header", "x-id"}, {"header", "token"}, {"query", "get"}])
      req.get('x-id'); req.getter('x-no'); req.header('token');
      req.headerMap('ignored'); req.query.get;
      JS
  end

  it "preserves expression reads between long masked and punctuation runs" do
    js_key_reads(<<-JS).should eq([{"query", "live"}, {"json", "title"}])
      delete ( /* removed */ (req.query.gone) );
      delete !((req.query.live));
      fn('req.body.skip', ...[req.body.title]); // trailing spaces
      JS
  end
end
