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
  it "decodes escaped wire keys without deriving keys from dynamic templates" do
    fields = ast_request_fields(<<-'JS')
      req.query['\uD83D\uDE80']; req.headers[`x-\x69d`];
      req.state[`\${fixed}`]; req.query[`part-${dynamic}`];
      JS
    fields.query_params.should eq(["🚀"])
    fields.header_params.should eq(["x-id"])
    fields.cookie_params.should eq(["${fixed}"])
  end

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

  it "keeps all known conditional sources and avoids guessing an unknown alternative" do
    fields = ast_request_fields(<<-JS)
      const q = flag ? req.query : req.query; q.page;
      const mixed = flag ? req.query : req.headers; mixed.sort;
      const unknown = flag ? req.query : other; unknown.fake;
      req.query.enabled ? req.query.yes : req.query.no;
      JS
    fields.query_params.should eq(["page", "sort", "enabled", "yes", "no"])
    fields.header_params.should eq(["sort"])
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

  it "follows a common alias across braced and unbraced branches" do
    expect_handler_fields(<<-JS, query: ["mode"], headers: ["x-id"])
      let data;
      if (req.query.mode) data = req.headers;
      else /* fallback */ { data = { ...req.headers }; }
      data["x-id"];
      JS
  end

  it "replaces the previous container and drops fields overwritten in both arms" do
    expect_handler_fields(<<-JS, cookies: ["sid"])
      let a = req.query, b = req.headers;
      if (flag) { a = req.state; b = {}; }
      else { ({state: a} = req); b = local; }
      a.sid; b.generated;
      JS
  end

  it "compares final writes after restoring arm locals and closures" do
    expect_handler_fields(<<-JS, query: ["page"], headers: ["token"], cookies: ["sid"])
      let q = req.query, h;
      if (flag) {
        let q = req.state; q.sid; h = q; h = req.headers;
      } else {
        const q = req.state; const later = () => { h = q; };
        h = req.headers;
      }
      q.page; h.token;
      JS
  end

  it "keeps sibling reads independent of writes and joins nested alternatives" do
    expect_handler_fields(<<-JS, query: ["mode", "before"], headers: ["token"])
      let a = req.query;
      if (req.query.mode) a = req.headers;
      else if (a.before) a = { ...req.headers };
      else a = req.headers;
      a.token;
      JS
  end

  it "separates ternary side effects from the value of each arm" do
    expect_handler_fields(<<-JS, query: ["mode"], headers: ["token"], cookies: ["sid"])
      let data = req.query;
      const other = req.query.mode ? (data = req.headers, req.state) : (data = req.headers, req.state);
      data.token; other.sid;
      JS
  end

  it "drops stale aliases while keeping both replacement kinds" do
    expect_handler_fields(<<-JS, headers: ["shared"], cookies: ["shared"])
      let a = req.query, b = req.headers;
      if (flag) a = req.state; else a = req.headers;
      flag ? (b = local) : (b = {});
      a.shared; b.generated;
      JS
  end

  it "retains only writes from the arm that continues after a guard" do
    expect_handler_fields(<<-JS, query: ["exit"], headers: ["token"], cookies: ["sid"])
      let a = req.query, b;
      if (flag) { a = req.headers; } else return req.query.exit;
      if (other) { b = req.query; throw new Error(b.exit); /* done */ }
      else b = req.state;
      a.token; b.sid;
      JS
  end

  it "keeps nested returns local to their function and optional branches" do
    expect_handler_fields(<<-JS, query: ["page"])
      let a = req.query, b;
      if (flag) { const cb = () => { return; }; if (maybe) return; }
      else { a = {}; b = req.headers; }
      a.page; b.fake;
      JS
  end

  it "restores joined aliases at loop, callback and lexical boundaries" do
    expect_handler_fields(<<-JS, query: ["page"], headers: ["inner", "loop"], cookies: ["local"])
      let data = req.query;
      const later = () => {
        if (flag) data = req.headers; else data = req.headers;
        data.inner;
      };
      while (ready) {
        flag ? (data = req.headers) : (data = req.headers);
        data.loop;
      }
      { let data; if (flag) data = req.state; else data = req.state; data.local; }
      data.page;
      JS
  end

  it "bounds nested joins and restores the walk depth" do
    choices = "flag ? other : " * 1000 + "last"
    depth = Fiber.current.noir_ts_walk_depth
    cutoffs = Fiber.current.noir_ts_walk_cutoffs
    expect_handler_fields("#{choices}; req.query.after;", query: ["after"])
    Fiber.current.noir_ts_walk_depth.should eq(depth)
    Fiber.current.noir_ts_walk_cutoffs.should be > cutoffs
  end

  it "skips unreachable reads after both arms exit but keeps hoisted functions" do
    expect_handler_fields(<<-JS, query: ["choice", "page"], headers: ["mode"], cookies: ["sid"])
      let fields = req.query;
      if (fields.choice) { return read(); }
      else if (req.headers.mode) throw new Error(req.state.sid);
      else return null;
      fields.unreachable;
      function read() { return fields.page; }
      JS
  end

  it "limits early exits to their block and keeps the continuing path" do
    expect_handler_fields(<<-JS, query: ["real"], headers: ["token"])
      const read = () => { return req.query.real; req.query.dead; };
      let fields;
      if (flag) { if (other) return read(); else throw new Error(); }
      else fields = req.headers;
      fields.token;
      JS
  end

  it "unions the incoming field map with a one-sided write in either arm" do
    expect_handler_fields(<<-JS, query: ["first", "second"], headers: ["first", "second"], cookies: ["second"])
      let a = req.query;
      if (flag) a = req.headers;
      a.first;
      if (next) log(a); else a = req.state;
      a.second;
      JS
  end

  it "tracks field maps alongside local objects without inventing local inputs" do
    expect_handler_fields(<<-JS, query: ["term"], headers: ["mode"], cookies: ["sid"])
      let a = {};
      if (flag) a = req.query;
      a.term;
      const b = flag ? req.headers : { mode: "default" };
      b.mode;
      let c = req.query;
      if (flag) c = {}; else c = req.state;
      c.sid;
      const local = flag ? {} : { generated: 1 };
      local.generated;
      JS
  end

  it "keeps ternary results separate from writes in nested branches" do
    expect_handler_fields(<<-JS, query: ["item", "mode"], headers: ["item"], cookies: ["item", "mode"])
      let fields;
      const out = flag ? (fields = req.headers, req.state) :
        (fields = next ? req.state : req.query, req.query);
      fields.item; out.mode;
      JS
  end

  it "propagates compatible origins through copies and stops at the first field" do
    expect_handler_fields(<<-JS, query: ["user", "page", "token"], headers: ["user", "page", "token"])
      const fields = flag ? req.query : req.headers;
      const { user, ...rest } = fields;
      user.nested;
      const copy = { ...rest };
      copy?.["page"]; 'token' in copy;
      copy.local = 1; delete copy.removed;
      const override = { ...fields, local: 1 };
      override.local;
      JS
  end

  it "keeps whole request and field map alternatives at their own depth" do
    expect_handler_fields(<<-JS, query: ["id"], headers: ["query", "local"])
      const source = flag ? req : req.headers;
      source.query.id;
      const copy = { ...source };
      copy.local;
      JS
  end

  it "discards overwritten inputs and isolates conditional writes in callbacks" do
    expect_handler_fields(<<-JS, query: ["outer"], headers: ["inner"], cookies: ["inner", "final"])
      let a = req.query;
      const work = () => {
        if (flag) a = req.state; else a = req.headers;
        a.inner;
      };
      a.outer;
      if (flag) a = req.headers; else a = req.state;
      a = req.state;
      a.final;
      JS
  end

  it "evaluates only reachable boolean branches including typed guards" do
    expect_handler_fields(<<-JS, query: ["page"], headers: ["token"], cookies: ["sid"])
      const a = (false as boolean) ? req.query.dead : req.headers;
      a.token;
      let b = req.state;
      if (true) { b = req.query; } else b = req.headers;
      b.page;
      if (false) b = req.state;
      if (false) return req.headers.dead; else return req.state.sid;
      req.query.unreachable;
      JS
  end

  it "does not revive an exited path or an uninitialized alternative" do
    expect_handler_fields(<<-JS, query: ["exit"], headers: ["key"], cookies: ["key"])
      let a = req.query, unbound;
      if (flag) { return a.exit; }
      else if (other) a = req.headers;
      else a = req.state;
      a.key;
      if (flag) unbound = req.query;
      unbound.unknown;
      JS
  end

  it "does not combine mutually exclusive outcomes of adjacent checks of the same flag" do
    expect_handler_fields(<<-JS, query: ["page"], cookies: ["page"])
      let fields = req.query;
      if (flag) fields = req.headers;
      // The same flag also controls the overwrite.
      if (flag) { fields = req.state; }
      fields.page;
      JS
  end

  it "keeps checks independent after the flag changes or a call intervenes" do
    expect_handler_fields(<<-JS, query: ["page", "next"], headers: ["page", "next"], cookies: ["page", "next"])
      let a = req.query, b = req.query;
      if (flag) a = req.headers;
      flag = other;
      if (flag) a = req.state;
      a.page;
      if (flag) b = req.headers;
      change();
      if (flag) b = req.state;
      b.next;
      JS
  end

  it "joins complementary initializers without retaining a replaced source" do
    expect_handler_fields(<<-JS, query: ["page", "locale"], headers: ["page", "locale"])
      let fields = req.state, fresh;
      if (flag) fields = req.query;
      if (!flag) { fields = req.headers; }
      fields.page;
      if (!flag) fresh = req.headers;
      if (flag) fresh = req.query;
      fresh.locale;
      JS
  end

  it "resolves dependent aliases against only the path that assigned them" do
    expect_handler_fields(<<-JS, query: ["name"], headers: ["token"], cookies: ["name", "token"])
      let a = req.query, left, right;
      if (flag) a = req.headers;
      if (!flag) left = a;
      if (flag) left = req.state;
      if (flag) right = a;
      if (!flag) right = req.state;
      left.name; right.token;
      JS
  end

  it "keeps the original path for reads following a guarded return" do
    expect_handler_fields(<<-JS, query: ["page"], headers: ["token"])
      let a = req.query;
      if (flag) a = req.headers;
      if (flag) return a.token;
      return a.page;
      JS
  end

  it "passes the matching writes to the correct arm and preserves further writes" do
    expect_handler_fields(<<-JS, query: ["prior", "page"], headers: ["token"], cookies: ["page"])
      let a = req.query;
      if (!flag) a = req.headers;
      if (flag) { log(a.prior); } else { log(a.token); a = req.state; }
      a.page;
      JS
  end

  it "uses the complementary path on a negated throw and avoids dead reads" do
    expect_handler_fields(<<-JS, query: ["reason"], cookies: ["sid"])
      let fields = req.query;
      if (flag) fields = req.state;
      if (!flag) throw new Error(fields.reason);
      else return fields.sid;
      fields.dead;
      JS
  end

  it "narrows a returned ternary through parentheses and type annotations" do
    expect_handler_fields(<<-JS, query: ["page"], headers: ["x-tag"])
      let data = req.query;
      if (!(flag as boolean)) { data = req["headers"]!; }
      return (flag ? data.page : data["x-tag"]) as string;
      JS
  end

  it "handles repeated negations and comments without dropping earlier reads" do
    expect_handler_fields(<<-JS, query: ["mode", "key"], headers: ["key"])
      let fields = req.state, temp;
      if (!flag) temp = req.query;
      if (!flag) temp = temp.mode;
      if (!!flag) fields = req.headers;
      /* between */ if (!flag) fields = req.query;
      fields.key;
      JS
  end

  it "distinguishes a cleared alias from an untouched alias in one arm" do
    expect_handler_fields(<<-JS, query: ["page"], headers: ["real"])
      let fields = req.query;
      if (flag) fields = other;
      if (flag) return [fields.fake, req.headers.real];
      return fields.page;
      JS
  end

  it "stops correlating guards at different conditions, mutations, and calls" do
    expect_handler_fields(<<-JS, query: ["a", "b", "c"], headers: ["a", "b", "c"], cookies: ["a", "b", "c"])
      let a = req.query, b = req.query, c = req.query;
      if (flag) a = req.headers;
      if (!other) a = req.state;
      a.a;
      if (flag) b = req.headers;
      flag = replacement;
      if (!flag) b = req.state;
      b.b;
      if (flag) c = req.headers;
      update();
      if (!flag) c = req.state;
      c.c;
      JS
  end

  it "evaluates dynamic selectors normally and does not reuse paths across callbacks" do
    expect_handler_fields(<<-JS, query: ["key", "outer"], headers: ["inner"], cookies: ["inner"])
      let fields = req.query;
      if (flag) fields = req[req.query.key];
      const run = () => {
        if (flag) fields = req.headers;
        if (!flag) fields = req.state;
        return fields.inner;
      };
      fields.outer;
      JS
  end

  it "does not correlate repeated calls or property tests" do
    expect_handler_fields(<<-JS, query: ["first", "second"], headers: ["first", "second"], cookies: ["first", "second"])
      let a = req.query, b = req.query;
      if (test()) a = req.headers;
      if (!test()) a = req.state;
      a.first;
      if (options.mode) b = req.headers;
      if (!options.mode) b = req.state;
      b.second;
      JS
  end

  it "keeps an intervening assignment to the tested flag visible" do
    expect_handler_fields(<<-JS, query: ["page"], headers: ["page"], cookies: ["page"])
      let a = req.query;
      if (flag) a = req.headers;
      if (flag) flag = other;
      if (flag) a = req.state;
      a.page;
      JS
  end
end
