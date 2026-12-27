require "spec"
require "../../../src/miniparsers/js_handler_request_fields"

private def ast_request_fields(body : String)
  source = "async function handler(req) { #{body} }"
  fields = nil.as(Noir::JSHandlerRequestFields?)
  Noir::TreeSitter.parse_js_family(source, "handler.ts") do |root|
    handler = Noir::TreeSitter.first_named_child(root)
    groups = {"query" => :query, "headers" => :header, "state" => :cookie, "payload" => :body}
    fields = Noir::JSHandlerRequestFields.new(source, groups, handler)
  end
  fields.not_nil!
end

private def expect_handler_fields(body : String, query = [] of String, headers = [] of String, cookies = [] of String)
  fields = ast_request_fields(body)
  fields.query_params.should eq(query)
  fields.header_params.should eq(headers)
  fields.cookie_params.should eq(cookies)
  fields.has_body?.should be_false
end

describe Noir::JSHandlerRequestFields do
  it "retains possible input aliases after conditional and exception blocks" do
    fields = ast_request_fields(<<-JS)
      let q = req.query;
      if (flag) { q = other; } q.afterIf;
      while (flag) { q = other; } q.afterLoop;
      try { work(); } catch (error) { q = other; } q.afterCatch;
      switch (flag) { case 1: { q = other; break; } } q.afterSwitch;
      { q = other; } q.local;
      req.query.real;
      JS
    fields.query_params.should eq(["afterIf", "afterLoop", "afterCatch", "afterSwitch", "real"])
  end

  it "restores nested aliases and unbound declarations without leaking closure writes" do
    fields = ast_request_fields(<<-JS)
      let q = req.query;
      { let q; q = req.headers; q['x-local']; }
      q.page;
      const later = () => { q = other; }; q.kept;
      { let q = req.query; { q = other; } q.fake; }
      { let local; local = req.query; } local.fake;
      q.after;
      JS
    fields.query_params.should eq(["page", "kept", "after"])
    fields.header_params.should eq(["x-local"])
  end

  it "reads computed method names before their parameters shadow the request" do
    fields = ast_request_fields(<<-JS)
      const object = { [req.query.selector](req) { return req.query.fake; } };
      class Handler { [req.headers['x-method']]() { return req.query.captured; } }
      JS
    fields.query_params.should eq(["selector", "captured"])
    fields.header_params.should eq(["x-method"])
  end

  it "shadows iteration targets while preserving pre-loop aliases on an empty iterable" do
    fields = ast_request_fields(<<-JS)
      let q = req.query; for (q of list) log(q.local); q.possible;
      var h = req.headers; for (var h in object) log(h.local); h['x-possible'];
      for (const req of list) log(req.query.fake);
      let input = req.query; for (let item of list) { input = other; } input.after;
      req.query.real;
      JS
    fields.query_params.should eq(["possible", "after", "real"])
    fields.header_params.should eq(["x-possible"])
  end

  it "follows the last sequence value while retaining preceding operand reads" do
    fields = ast_request_fields(<<-JS)
      const q = (log(req.headers['x-log']), req.query); q.page;
      const h = (req.query.traced, req.headers); h['x-id'];
      const other = (req.query, unrelated); other.fake;
      JS
    fields.query_params.should eq(["page", "traced"])
    fields.header_params.should eq(["x-log", "x-id"])
  end

  it "follows awaited containers through TypeScript wrappers without promoting scalar results" do
    fields = ast_request_fields(<<-TS)
      const q = await (req.query as Query); q.page;
      const { term } = await req.query;
      const scalar = await req.query.user; scalar.fake;
      const unknown = await load(); unknown.fake;
      TS
    fields.query_params.should eq(["page", "term", "user"])
  end

  it "keeps a conditional alias only when both alternatives name the same input kind" do
    fields = ast_request_fields(<<-JS)
      const q = flag ? req.query : req.query; q.page;
      const mixed = flag ? req.query : req.headers; mixed.fake;
      const unknown = flag ? req.query : other; unknown.fake;
      req.query.enabled ? req.query.yes : req.query.no;
      JS
    fields.query_params.should eq(["page", "enabled", "yes", "no"])
    fields.header_params.should be_empty
  end

  it "ignores TypeScript type queries but keeps runtime typeof operands" do
    fields = ast_request_fields(<<-TS)
      type Query = typeof req.query.phantom;
      interface Headers { field: typeof req.headers['x-phantom']; }
      const value: typeof req.query.typeOnly = other;
      typeof req.query.real;
      TS
    fields.query_params.should eq(["real"])
    fields.header_params.should be_empty
  end

  it "reads canonical safe integer keys without guessing computed numeric expressions" do
    fields = ast_request_fields(<<-JS)
      req.query[0]; const {2: second} = req.query; req.query[12];
      req.query[index]; req.query[1 + 1]; req.query[9007199254740993];
      JS
    fields.query_params.should eq(["0", "2", "12"])
  end

  it "propagates block assignments while restoring lexical shadows and isolating closures" do
    fields = ast_request_fields(<<-JS)
      let q = req.query; { q = other; } q.fake;
      let input; { input = req.query; } input.page;
      const h = req.headers; { const h = other; h.fake; } h['x-id'];
      var cookies = req.state; { var cookies = other; } cookies.fake;
      const later = () => { req = other; };
      req.query.real;
      JS
    fields.query_params.should eq(["page", "real"])
    fields.header_params.should eq(["x-id"])
    fields.cookie_params.should be_empty
  end

  it "stops following incremented aliases and retains updated input fields" do
    fields = ast_request_fields(<<-JS)
      let q = req.query; q++; q.fake;
      let h = req.headers; --h; h.fake;
      req.query.count++; --req.query.remaining; req.query.real;
      JS
    fields.query_params.should eq(["count", "remaining", "real"])
    fields.header_params.should be_empty
  end

  it "invalidates aliases after compound assignments while keeping member operand reads" do
    fields = ast_request_fields(<<-JS)
      let q = req.query; q += ''; q.fake;
      let h = req.headers; h &&= other; h.fake;
      let keep = req.query; keep ||= {}; keep.still; keep ??= {}; keep.also;
      req.query.count += req.query.step;
      req.query.real;
      JS
    fields.query_params.should eq(["still", "also", "count", "step", "real"])
    fields.header_params.should be_empty
  end

  it "limits class expression names to their class and shadows class declarations" do
    fields = ast_request_fields(<<-JS)
      const Local = class req { value = req.query.fake; method() { return req.query.fake; } };
      const Capture = class { value = req.query.captured; };
      { req.query.before; class req { value = req.query.fake; } req.query.after; }
      req.query.real;
      JS
    fields.query_params.should eq(["captured", "real"])
  end

  it "honors hoisted function declarations without leaking block shadows" do
    fields = ast_request_fields(<<-JS)
      { req.query.before; function req() {} req.query.after; }
      { req.query.beforeGenerator; function* req() {} req.query.afterGenerator; }
      req.query.real;
      JS
    fields.query_params.should eq(["real"])
    ast_request_fields("req.query.before; function req() {} req.query.after;").query_params.should be_empty
  end

  it "shadows a captured request with a function expression name but not a method key" do
    fields = ast_request_fields(<<-JS)
      const read = function req() { return req.query.fake; };
      const stream = function* req() { yield req.query.fake; };
      const capture = function named() { return req.query.real; };
      const object = { req() { return req.query.method; } };
      JS
    fields.query_params.should eq(["real", "method"])
  end

  it "limits lexical for bindings to the loop and reads the body before the increment" do
    fields = ast_request_fields(<<-JS)
      for (let req = other; req.ok; req = next) log(req.query.fake);
      for (let q = req.query; q.ready; q = other) log(q.page);
      req.query.real;
      JS
    fields.query_params.should eq(["ready", "page", "real"])
    ast_request_fields("for (var req = other; req.ok; req = next) {} req.query.fake;").query_params.should be_empty
  end

  it "follows object rest copies of request field containers" do
    fields = ast_request_fields(<<-JS)
      const { omitted, ...q } = req.query; q.page;
      const { unused, ...h } = req.headers; h['x-id'];
      const { query, ...other } = req; other.query.fake;
      const [first, ...array] = req.query.list; array.fake;
      JS
    fields.query_params.should eq(["omitted", "page", "list"])
    fields.header_params.should eq(["unused", "x-id"])
  end

  it "visits typed callback defaults before binding their parameters" do
    expect_handler_fields(<<-TS, query: ["fallback", "page"], headers: ["token"])
      const cb = (item: Item = req.query.fallback, h?: H) => [item.fake, h.fake, req.headers.token];
      const local = (req: Other) => req.query.fake;
      req.query.page;
      TS
  end

  it "bounds deep expressions and still visits later statements" do
    chain = "req.query" + ".next" * 3000
    blocks = "{" * 1500 + "work();" + "}" * 1500
    depth = Fiber.current.noir_ts_walk_depth
    cutoffs = Fiber.current.noir_ts_walk_cutoffs
    expect_handler_fields("#{chain}; #{blocks} req.query.after;", query: ["after"])
    Fiber.current.noir_ts_walk_depth.should eq(depth)
    Fiber.current.noir_ts_walk_cutoffs.should be > cutoffs
  end

  it "binds consecutive declarators in order and preserves var writes" do
    expect_handler_fields(<<-JS, query: ["term"], headers: ["token"], cookies: ["sid"])
      let q = req.query, h = req.headers, alias = q;
      { var c = req.state; let alias = other; alias.hidden; }
      alias.term; h.token; c.sid;
      JS
  end

  it "visits dynamic selectors even for unrelated receivers and writes" do
    expect_handler_fields(<<-JS, query: ["which", "key"], headers: ["selector"])
      cache[req.query.which].ignored;
      req.headers[req.query.key] = value;
      delete req.state[req.headers.selector];
      JS
  end

  it "tracks the value returned by chained and inline assignments" do
    expect_handler_fields(<<-JS, query: ["first", "second", "page"], headers: ["token"])
      let a, b; a = b = req.query;
      a.first; b.second; (a = req.headers).token;
      const scalar = (b = req.query.page); scalar.fake; b.fake;
      JS
  end

  it "unwraps parenthesized assignments without reading written keys" do
    expect_handler_fields(<<-JS, query: ["page"], headers: ["token"])
      let q = req.query; (q) = other; q.fake;
      let h; (h) = req.headers; h.token;
      (req.query.generated) = req.query.page;
      JS
  end

  it "evaluates member references before assignment values" do
    expect_handler_fields(<<-JS, query: ["user", "index", "value"])
      let q = req.query;
      q.user.name = (q = other);
      cache[req.query.index] = req.query.value;
      q.fake;
      JS
  end

  it "invalidates wrapped update targets and retains member updates" do
    expect_handler_fields(<<-JS, query: ["count"])
      let q = req.query; (q)++; q.fake;
      let h = req.headers; --(h); h.fake;
      (req.query.count)++;
      JS
  end

  it "invalidates wrapped compound targets and retains member reads" do
    expect_handler_fields(<<-JS, query: ["total", "step"])
      let q = req.query; (q) += 1; q.fake;
      (req.query.total) += req.query.step;
      JS
  end

  it "isolates unbraced branch writes from siblings and later reads" do
    expect_handler_fields(<<-JS, query: ["alternative", "then", "after"], headers: ["flag"])
      let q = req.query;
      if (req.headers.flag) q = other; else log(q.alternative);
      if (flag) log(q.then); else q = other;
      q.after;
      JS
  end

  it "isolates ternary effects while retaining matching result kinds" do
    expect_handler_fields(<<-JS, query: ["alternative", "after"], headers: ["token"])
      let q = req.query;
      flag ? (q = other) : q.alternative;
      q.after; let a;
      const h = flag ? (a = req.headers) : req.headers;
      a.fake; h.token;
      JS
  end

  it "keeps zero-iteration paths for unbraced while loops" do
    expect_handler_fields(<<-JS, query: ["page"], headers: ["more"])
      let q = req.query; while (req.headers.more) q = other; q.page;
      let h; while (ready) h = req.headers; h.fake;
      JS
  end

  it "isolates for updates without undoing the initializer" do
    expect_handler_fields(<<-JS, query: ["inner", "after"], headers: ["token"])
      let q = req.query; for (; flag; q = other) log(q.inner); q.after;
      let h; for (h = req.headers; flag;) h = other; h.token;
      let c; for (; flag; c = req.state) {} c.fake;
      JS
  end

  it "visits each switch arm with the incoming bindings" do
    expect_handler_fields(<<-JS, query: ["page", "fallback", "after"], headers: ["mode"])
      let q = req.query;
      switch (req.headers.mode) {
        case "local": q = other; q.fake; break;
        case "query": log(q.page); break;
        default: log(q.fallback); q = other;
      }
      q.after;
      JS
  end

  it "retains input aliases across optional logical operands" do
    expect_handler_fields(<<-JS, query: ["page"], headers: ["token"], cookies: ["sid"])
      let q = req.query; flag && (q = other); q.page;
      let h = req.headers; ready || (h = other); h.token;
      let c = req.state; cached ?? (c = other); c.sid;
      let maybe; ready && (maybe = req.query); maybe.fake;
      JS
  end

  it "records literal key tests without guessing dynamic keys" do
    expect_handler_fields(<<-JS, query: ["page", "2", "selector"], headers: ["x-token"], cookies: ["sid"])
      const q = req.query; 'page' in q; 2 in q;
      'x-token' in req.headers; `sid` in req.state;
      req.query.selector in req.headers;
      dynamic in q; 'ignored' in unrelated;
      JS
  end

  it "evaluates computed assignment targets in patterns and loops" do
    expect_handler_fields(<<-JS, query: ["key", "user"], cookies: ["sid"])
      ({name: cache[req.query.key]} = data);
      [req.query.user.name, req.headers.generated] = values;
      for (out[req.state.sid] of items) log(out);
      JS
  end

  it "follows logical results for known containers only" do
    expect_handler_fields(<<-JS, query: ["page"], headers: ["token"], cookies: ["sid"])
      const h = req.query && req.headers; h.token;
      const q = req.query || req.query.unreachable; q.page;
      const c = req.state ?? req.query.skipped; c.sid;
      const maybe = flag && req.query; maybe.fake;
      const comparison = value === req.query; comparison.fake;
      const present = 'token' in req.headers; present.fake;
      JS
  end

  it "distinguishes logical assignment results from overwritten aliases" do
    expect_handler_fields(<<-JS, query: ["page"], headers: ["token"], cookies: ["sid", "kept"])
      let q = req.query; (q ||= req.query.skipped).page;
      q &&= req.headers; q.token;
      let h = req.state; (h ??= other).sid;
      let flag; flag &&= (h = other); h.kept;
      JS
  end

  it "follows sole object spreads without guessing overridden fields" do
    expect_handler_fields(<<-JS, query: ["page", "defaultValue", "user"], headers: ["token"], cookies: ["sid"])
      const q = { ...req.query }; q.page;
      const h = { /* copy */ ...req.headers }; h.token;
      const c = { ...req.state }; c.sid;
      const local = { ...req.query, fake: req.query.defaultValue }; local.fake;
      const scalar = { ...req.query.user }; scalar.fake;
      const request = { ...req }; request.query.fake;
      JS
  end

  it "makes for body assignments visible to updates but not later statements" do
    expect_handler_fields(<<-JS, query: ["page"], headers: ["token"])
      let q = req.query;
      for (; flag; log(q.local)) { q = other; }
      q.page;
      let h; for (; flag; log(h.token)) { h = req.headers; }
      h.fake;
      JS
  end

  it "propagates writes from the first do iteration" do
    expect_handler_fields(<<-JS, query: ["page"], headers: ["again", "token"])
      let q = req.query, h;
      do { q = other; h = req.headers; } while (h.again);
      q.fake; h.token; req.query.page;
      JS
  end

  it "propagates cleanup assignments while restoring lexical shadows" do
    expect_handler_fields(<<-JS, headers: ["token"], cookies: ["sid"])
      let q = req.query, h;
      try { work(); } finally { q = other; h = req.headers; const c = req.state; c.sid; }
      q.fake; h.token; c.fake;
      JS
  end

  it "keeps self shadows inside single statement blocks" do
    expect_handler_fields(<<-JS, query: ["real"])
      { function req() { return req.query.fake; } }
      { class req { field = req.query.fake; } }
      { req.query.real; }
      JS
  end

  it "restores the outer value after rebinding an identical lexical alias" do
    expect_handler_fields(<<-JS, query: ["page"], headers: ["token"])
      let q = req.query;
      { let q = req.query; q = other; q.fake; }
      q.page;
      const read = () => { let h; h = req.headers; h.token; };
      h.fake;
      JS
  end

  it "reads evaluated defaults in object and array assignment patterns" do
    expect_handler_fields(<<-JS, query: ["name"], headers: ["token"], cookies: ["sid"])
      let a, b;
      ({name: a = req.headers.token} = req.query);
      [b = req.state.sid] = values;
      a.fake; b.fake;
      JS
  end

  it "preserves aliases when a destructuring default is skipped" do
    expect_handler_fields(<<-JS, query: ["name", "page"])
      let q = req.query;
      const { name = (q = other) } = req.query;
      q.page;
      let h; const [item = (h = req.headers)] = values;
      h.fake;
      JS
  end
end
