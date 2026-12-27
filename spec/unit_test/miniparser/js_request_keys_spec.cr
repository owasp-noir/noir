require "spec"
require "../../../src/miniparsers/js_request_fields"

describe "JavaScript request keys" do
  it "requires exact literal validation targets" do
    fields = Noir::JSRequestFields.new(<<-JS)
      c.req.valid('query').term; c.req.valid("cookie").sid;
      c.req.valid(`form`).file; c.req.valid('json' + kind).fake;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "term"}, {"cookie", "sid"}, {"form", "file"}])
  end

  it "retains quoted delimiters but rejects multiline string fragments" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req['query']['a]b']; req.query['a]b']; req.body['title,slug'];
      req.query['not
      a-key']; req.body['ok'];
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "a]b"}, {"json", "title,slug"}, {"json", "ok"}])
  end

  it "keeps repeated call keys distinct across input types" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req.get('x-tag'); req.get('x-tag'); getCookie(c, 'x-tag');
      c.req.query('x-tag'); req.get('x-tag' + suffix); req.get(123);
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"header", "x-tag"}, {"cookie", "x-tag"}, {"query", "x-tag"}])
  end

  it "does not label primitive arguments or receivers as symbolic keys" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req.headers[true]; req.cookies[null]; req.get(undefined);
      getCookie(c, false); req.get(this); req.headers['true']; req.get(KEY);
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"header", "true"}, {"header", "KEY"}])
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
    fields = Noir::JSRequestFields.new(<<-JS)
      req.headers[OUT]! = value; req.cookies[FN]!();
      req.headers[CHECK]! === value; req.cookies[READ]!.trim();
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"header", "CHECK"}, {"cookie", "READ"}])
  end

  it "allows a trailing comma on a single validation argument" do
    fields = Noir::JSRequestFields.new(<<-JS)
      c.req.valid('form', /* keep */).item;
      const q = c.req.valid('query',); q.term;
      c.req.valid('cookie', other).fake;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"form", "item"}, {"query", "term"}])
  end

  it "decodes escaped quotes without losing adjacent UTF-8 bytes" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req.query['user\\'s']; req.get('x\\/tag'); req.body['한\\'글'];
      req.query['user\\'s' + suffix];
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "user's"}, {"header", "x/tag"}, {"json", "한'글"}])
  end

  it "keeps escaped template punctuation but rejects live substitutions" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req.params[`a\\`b`]; req.get(`x-\\${id}`); req.query[`\\`${id}`];
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"path", "a`b"}, {"header", "x-${id}"}])
  end

  it "removes line continuations from string keys" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req.query['first\\
      name']; req.get('x-\\
      id');
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "firstname"}, {"header", "x-id"}])
  end

  it "decodes hexadecimal units and skips incomplete or control escapes" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req.get('x\\x2Did'); req.query['caf\\xe9']; req['qu\\x65ry'].term;
      req.get('x\\x0d'); req.body['bad\\xZZ']; req.params['\\xA'];
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"header", "x-id"}, {"query", "café"}, {"query", "term"}])
  end

  it "decodes fixed width Unicode across request groups and readers" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req['\\u0071uery']['\\uD56D\\uBAA9']; c.req.valid('j\\u0073on').user;
      req.headers['x-\\u00e9']; req.body['\\uD800']; req.get('\\uDFFF');
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "항목"}, {"json", "user"}, {"header", "x-é"}])
  end

  it "combines surrogate pairs and rejects broken pairs" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req.body['go\\uD83D\\uDE80']; req.query['\\ud800\\u0041'];
      req.headers['a\\udc00']; req.params['\\ud83d'];
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"json", "go🚀"}])
  end

  it "bounds braced Unicode escapes before converting to a character" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req.query['\\u{1f680}']; req.get('x-\\u{000000061}');
      req.query['\\u{110000}']; req.body['\\u{FFFFFFFF}']; req.body['\\u{}'];
      req.query['\\u{d800}']; req.get('x-\\u{ab');
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "🚀"}, {"header", "x-a"}])
  end

  it "treats raw and escaped control characters consistently" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req.get('bad	key'); req.body['bad\\x09key']; req.query['ok'];
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "ok"}])
  end

  it "unwraps grouped literal properties and container keys" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req[(('query'))][('page')]; req.body?.[( /* label */ 'title' )];
      req.query[('ignore', other)]; req.body[('prefix') + name];
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "page"}, {"json", "title"}])
  end

  it "requires closed literal arguments before accepting grouped readers" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req.get((('x-tag'))); c.req.valid(('form')).title;
      getCookie(c, ('sid')); req.get(('bad' + suffix)); req.get(fn('fake'));
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"header", "x-tag"}, {"form", "title"}, {"cookie", "sid"}])
  end

  it "understands TypeScript literal const assertions inside key expressions" do
    fields = Noir::JSRequestFields.new(<<-JS)
      req.query['page' as const]; req.get(('x-id' as const));
      c.req.valid('json' as const).name; req.headers['x' as constant];
      req.params['user' as const + suffix];
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "page"}, {"header", "x-id"}, {"json", "name"}])
  end

  it "shares key decoding with computed and quoted destructuring" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const { [`sort-by`]: order, 'user\\'s': user, [("q" as const)]: term } = req.query;
      const { ['\\u0062ody']: { title } } = req;
      const { [`x-${suffix}`]: bad, ['part' + key]: other } = req.headers;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "sort-by"}, {"query", "user's"}, {"query", "q"}, {"json", "title"}])
  end

  it "tracks non-ASCII binding keys and combining marks" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const { 이름, 도시: city, prénom, $値 = 1, 2: two } = req.body;
      const { [동적]: skip } = req.query;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"json", "이름"}, {"json", "도시"}, {"json", "prénom"}, {"json", "$値"}, {"json", "2"}])
  end

  it "binds renamed Unicode request groups in signatures and declarations" do
    fields = Noir::JSRequestFields.new(<<-JS)
      ({query: 검색, body: 내용}) => {
        const { headers: 헤더 } = req;
        return [검색.page, 내용.제목, 헤더.accept];
      }
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "page"}, {"json", "제목"}, {"header", "accept"}])
  end

  it "keeps Unicode object rest aliases local to the source map" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const { page, ...나머지 } = req.query;
      나머지.sort; const { name, ...残り } = req.body; 残り.title;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "page"}, {"query", "sort"}, {"json", "name"}, {"json", "title"}])
  end

  it "tracks local Unicode request maps through reassignment" do
    fields = Noir::JSRequestFields.new(<<-JS)
      let 검색 = req.query; 검색.이름; 검색 = other; 검색.fake;
      const 요청: Body = req.body; 요청.title;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "이름"}, {"json", "title"}])
  end

  it "copies complete Unicode aliases without matching prefixes" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const 원본 = req.query; const copy = (원본); copy.limit;
      const { page } = 원본; const bad = 원본값; bad.fake;
      const scalar = 원본.id; scalar.fake;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "limit"}, {"query", "page"}, {"query", "id"}])
  end

  it "keeps awaited and typed initializers separate from await prefixes" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const term = awaitable.query; term.fake;
      const data = await c.req.json(); data.user;
      const input: Data = await c.req.json(); input.title;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"json", "user"}, {"json", "title"}])
  end

  it "keeps signatures with leading comments and spaced object patterns" do
    fields = Noir::JSRequestFields.new(<<-JS)
      /* docs */ export default async function handler( /* arg */ { body: data }) {
        return data.title;
      }
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"json", "title"}])
  end

  it "avoids treating spread defaults as rest names" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const { query, body: data } = req;
      const { limit = fn(...args), ...other } = query;
      other.page; data.title; args.fake;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "limit"}, {"query", "page"}, {"json", "title"}])
  end

  it "unwraps awaited readers inside typed and nested parentheses" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const data: Data = (await c.req.json()); data.name;
      const form = await(c.req.formData()); form.get('file');
      const { title } = ((await ctx.request.body.json()));
      const scalar = (await c.req.json()).value; scalar.fake;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"json", "name"}, {"form", "file"}, {"json", "title"}])
  end

  it "identifies complete request roots with bracketed controller contexts" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const q = this['ctx'].query; q.term;
      const { title } = this?.['ctx'].request.body;
      const { query: bad } = req값; bad.fake;
      const { body: other } = request$; other.fake;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "term"}, {"json", "title"}])
  end

  it "distinguishes context and reader roots with common prefixes" do
    fields = Noir::JSRequestFields.new(<<-JS)
      const data = await ctx.request.body.json(); data.real;
      const other = await ctxExtra.request.body.json(); other.fake;
      const input = await custom.req.json(); input.item;
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"json", "real"}, {"json", "item"}])
  end

  it "compares complete Hono receiver properties including bracket escapes" do
    fields = Noir::JSRequestFields.new(<<-JS)
      other.response.query('ignored'); other.reqExtra.query('ignored');
      custom['\\u0072eq'].query('page'); custom.req.header('x-app');
      JS
    fields.map { |field| {field.type, field.name} }.should eq([{"query", "page"}, {"header", "x-app"}])
  end
end
