require "../../spec_helper"
require "../../../src/utils/*"
require "../../../src/models/logger"
require "../../../src/models/endpoint"
require "../../../src/miniparsers/js_route_extractor"

describe Noir::JSRouteExtractor do
  describe "definition_body" do
    it "reads past a plain return type to the body" do
      src = "export function f(socket: Socket): void {\n  socket.on(\"a\", () => {});\n}\n"
      Noir::JSRouteExtractor.definition_body(src, 1).should contain("socket.on(\"a\"")
      src = "function g(x): string[] {\n  return [x];\n}\n"
      Noir::JSRouteExtractor.definition_body(src, 1).strip.should eq("return [x];")
    end

    it "still skips the braces of an object return type" do
      src = "function v(ctx): Promise<{ a: A }> {\n  return run(ctx);\n}\n"
      Noir::JSRouteExtractor.definition_body(src, 1).strip.should eq("return run(ctx);")
    end
  end

  describe "definition_body" do
    it "keeps a concise arrow handler to its own line when no semicolon ends it" do
      src = "router.get('/', (req, res) => res.json(db.things))\n\nrouter.post('/', (req, res, next) => {\n  if (!req.user) return res.status(401).end()\n  next()\n})\n"
      Noir::JSRouteExtractor.definition_body(src, 1).should eq("router.get('/', (req, res) => res.json(db.things))")
      Noir::JSRouteExtractor.definition_body(src, 3).should contain("res.status(401)")
    end

    it "still follows a curried arrow onto the next line, and a function after an arrow argument" do
      src = "export const verify = (opts) =>\n  async (req, res, next) => {\n    next()\n  }\n"
      Noir::JSRouteExtractor.definition_body(src, 1).strip.should eq("next()")
      src = "app.use(wrap((x) => x), function (req, res) {\n  res.send(1)\n})\n"
      Noir::JSRouteExtractor.definition_body(src, 1).strip.should eq("res.send(1)")
    end
  end

  describe "propagate_mount_prefixes" do
    it "expands a self-mount and an a -> b -> a cycle at most once" do
      edges = [
        {"root", "/r", "a"},
        {"a", "/x", "b"}, {"a", "/z", "b"}, {"b", "/y", "a"},
        {"s", "/v1", "s"},
      ]
      prefixes = {"root" => [""], "s" => [""]}
      Noir::JSRouteExtractor.propagate_mount_prefixes(edges, prefixes)
      prefixes["a"].should eq(["/r"])
      prefixes["b"].should eq(["/r/x", "/r/z"])
      prefixes["s"].should eq([""])
    end

    it "keeps a shared router's fan-in across many mounts" do
      edges = (1..80).map { |n| {"root", "/m#{n}", "shared"} }
      prefixes = {"root" => [""]}
      Noir::JSRouteExtractor.propagate_mount_prefixes(edges, prefixes).should be_false
      prefixes["shared"].size.should eq(80)
    end

    it "starts an unprefixed parent from the fallback without recording it" do
      prefixes = {} of String => Array(String)
      Noir::JSRouteExtractor.propagate_mount_prefixes([{"p", "/c", "c"}], prefixes, ["/f"])
      prefixes.should eq({"c" => ["/f/c"]})
    end
  end

  describe "normalize_http_method" do
    it "normalizes DEL to DELETE" do
      Noir::JSRouteExtractor.normalize_http_method("DEL").should eq("DELETE")
      Noir::JSRouteExtractor.normalize_http_method("del").should eq("DELETE")
    end

    it "keeps standard methods unchanged" do
      Noir::JSRouteExtractor.normalize_http_method("GET").should eq("GET")
      Noir::JSRouteExtractor.normalize_http_method("POST").should eq("POST")
      Noir::JSRouteExtractor.normalize_http_method("PUT").should eq("PUT")
      Noir::JSRouteExtractor.normalize_http_method("DELETE").should eq("DELETE")
      Noir::JSRouteExtractor.normalize_http_method("PATCH").should eq("PATCH")
      Noir::JSRouteExtractor.normalize_http_method("HEAD").should eq("HEAD")
      Noir::JSRouteExtractor.normalize_http_method("QUERY").should eq("QUERY")
    end

    it "uppercases methods" do
      Noir::JSRouteExtractor.normalize_http_method("get").should eq("GET")
      Noir::JSRouteExtractor.normalize_http_method("post").should eq("POST")
    end

    it "keeps ALL as ALL" do
      Noir::JSRouteExtractor.normalize_http_method("ALL").should eq("ALL")
      Noir::JSRouteExtractor.normalize_http_method("all").should eq("ALL")
    end

    it "keeps OPTIONS" do
      Noir::JSRouteExtractor.normalize_http_method("OPTIONS").should eq("OPTIONS")
    end

    it "returns uppercased unknown methods" do
      Noir::JSRouteExtractor.normalize_http_method("custom").should eq("CUSTOM")
    end
  end

  describe "extract_body_params" do
    it "extracts destructured body params" do
      handler = "{ const { name, email } = req.body; }"
      endpoint = Endpoint.new("/test", "POST")
      Noir::JSRouteExtractor.extract_body_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "name" && p.param_type == "json" }.should be_true
      endpoint.params.any? { |p| p.name == "email" && p.param_type == "json" }.should be_true
    end

    it "extracts direct property access body params" do
      handler = "{ const name = req.body.username; }"
      endpoint = Endpoint.new("/test", "POST")
      Noir::JSRouteExtractor.extract_body_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "username" && p.param_type == "json" }.should be_true
    end

    it "extracts bracket notation body params" do
      handler = "{ const val = req.body['token']; }"
      endpoint = Endpoint.new("/test", "POST")
      Noir::JSRouteExtractor.extract_body_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "token" && p.param_type == "json" }.should be_true
    end

    it "extracts Hono-style json body params" do
      handler = "{ const { name, age } = await c.req.json(); }"
      endpoint = Endpoint.new("/test", "POST")
      Noir::JSRouteExtractor.extract_body_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "name" && p.param_type == "json" }.should be_true
      endpoint.params.any? { |p| p.name == "age" && p.param_type == "json" }.should be_true
    end

    it "extracts Hono-style parseBody form params" do
      handler = "{ const { file, description } = await c.req.parseBody(); }"
      endpoint = Endpoint.new("/test", "POST")
      Noir::JSRouteExtractor.extract_body_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "file" && p.param_type == "form" }.should be_true
      endpoint.params.any? { |p| p.name == "description" && p.param_type == "form" }.should be_true
    end

    it "reads a local bound to the request body" do
      handler = "{ const body = req.body || {}; const data = ctx.request.body; const { email } = data; f(body.title, body['slug']); }"
      endpoint = Endpoint.new("/test", "POST")
      Noir::JSRouteExtractor.extract_body_params(handler, endpoint)
      endpoint.params.map { |p| {p.name, p.param_type} }.sort!.should eq([{"email", "json"}, {"slug", "json"}, {"title", "json"}])
    end

    it "does not alias a member of the body or Koa's response body" do
      handler = "{ const user = req.body.user; const out = ctx.body; f(user.name, out.id); }"
      endpoint = Endpoint.new("/test", "POST")
      Noir::JSRouteExtractor.extract_body_params(handler, endpoint)
      endpoint.params.map(&.name).should eq(["user"])
    end

    it "reads Hono json/parseBody locals and type arguments" do
      handler = "{ const body = await c.req.json<{ a: string }>(); const form = await c.req.parseBody({ all: true }); const { n } = await c.req.json<T>(); f(body.a, form['avatar'], n); }"
      endpoint = Endpoint.new("/test", "POST")
      Noir::JSRouteExtractor.extract_body_params(handler, endpoint)
      endpoint.params.map { |p| {p.name, p.param_type} }.sort!.should eq([{"a", "json"}, {"avatar", "form"}, {"n", "json"}])
    end
  end

  describe "extract_query_params" do
    it "extracts destructured query params" do
      handler = "{ const { page, limit } = req.query; }"
      endpoint = Endpoint.new("/test", "GET")
      Noir::JSRouteExtractor.extract_query_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "page" && p.param_type == "query" }.should be_true
      endpoint.params.any? { |p| p.name == "limit" && p.param_type == "query" }.should be_true
    end

    it "extracts direct query property access" do
      handler = "{ const p = req.query.search; }"
      endpoint = Endpoint.new("/test", "GET")
      Noir::JSRouteExtractor.extract_query_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "search" && p.param_type == "query" }.should be_true
    end

    it "extracts Hono-style query params" do
      handler = "{ const q = c.req.query('search'); }"
      endpoint = Endpoint.new("/test", "GET")
      Noir::JSRouteExtractor.extract_query_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "search" && p.param_type == "query" }.should be_true
    end

    it "extracts Hono-style queries params" do
      handler = "{ const tags = c.req.queries('tag'); }"
      endpoint = Endpoint.new("/test", "GET")
      Noir::JSRouteExtractor.extract_query_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "tag" && p.param_type == "query" }.should be_true
    end

    it "reads Hono's whole-query object, not a single-key read" do
      handler = "{ const { page } = c.req.query(); const q = c.req.query(); const s = c.req.query('s'); f(q.limit, s.length); }"
      endpoint = Endpoint.new("/test", "GET")
      Noir::JSRouteExtractor.extract_query_params(handler, endpoint)
      endpoint.params.map(&.name).sort!.should eq(["limit", "page", "s"])
    end
  end

  describe "extract_header_params" do
    it "extracts bracket notation header params" do
      handler = "{ const auth = req.headers['authorization']; }"
      endpoint = Endpoint.new("/test", "GET")
      Noir::JSRouteExtractor.extract_header_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "authorization" && p.param_type == "header" }.should be_true
    end

    it "extracts dot notation header params" do
      handler = "{ const ct = req.headers.host; }"
      endpoint = Endpoint.new("/test", "GET")
      Noir::JSRouteExtractor.extract_header_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "host" && p.param_type == "header" }.should be_true
    end

    it "extracts Express-style req.header() params" do
      handler = "{ const ct = req.header('Content-Type'); }"
      endpoint = Endpoint.new("/test", "GET")
      Noir::JSRouteExtractor.extract_header_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "Content-Type" && p.param_type == "header" }.should be_true
    end

    it "extracts Koa-style ctx.get() header params" do
      handler = "{ const auth = ctx.get('Authorization'); }"
      endpoint = Endpoint.new("/test", "GET")
      Noir::JSRouteExtractor.extract_header_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "Authorization" && p.param_type == "header" }.should be_true
    end

    it "extracts Hono-style header params" do
      handler = "{ const token = c.req.header('X-API-Key'); }"
      endpoint = Endpoint.new("/test", "GET")
      Noir::JSRouteExtractor.extract_header_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "X-API-Key" && p.param_type == "header" }.should be_true
    end
  end

  describe "extract_cookie_params" do
    it "extracts Express-style cookie params" do
      handler = "{ const sid = req.cookies.session_id; }"
      endpoint = Endpoint.new("/test", "GET")
      Noir::JSRouteExtractor.extract_cookie_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "session_id" && p.param_type == "cookie" }.should be_true
    end

    it "extracts Koa-style cookie params" do
      handler = "{ const token = ctx.cookies.get('session'); }"
      endpoint = Endpoint.new("/test", "GET")
      Noir::JSRouteExtractor.extract_cookie_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "session" && p.param_type == "cookie" }.should be_true
    end

    it "extracts Hono-style getCookie params" do
      handler = "{ const val = getCookie(c, 'auth_token'); }"
      endpoint = Endpoint.new("/test", "GET")
      Noir::JSRouteExtractor.extract_cookie_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "auth_token" && p.param_type == "cookie" }.should be_true
    end
  end

  describe "extract_path_params" do
    it "extracts Express-style path params with dot notation" do
      handler = "{ const id = req.params.id; }"
      endpoint = Endpoint.new("/test/:id", "GET")
      Noir::JSRouteExtractor.extract_path_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "id" && p.param_type == "path" }.should be_true
    end

    it "extracts bracket notation path params" do
      handler = "{ const id = req.params['userId']; }"
      endpoint = Endpoint.new("/test/:userId", "GET")
      Noir::JSRouteExtractor.extract_path_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "userId" && p.param_type == "path" }.should be_true
    end

    it "extracts Hono-style path params" do
      handler = "{ const id = c.req.param('id'); }"
      endpoint = Endpoint.new("/test/:id", "GET")
      Noir::JSRouteExtractor.extract_path_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "id" && p.param_type == "path" }.should be_true
    end

    it "extracts Koa-style path params" do
      handler = "{ const id = ctx.params.id; }"
      endpoint = Endpoint.new("/test/:id", "GET")
      Noir::JSRouteExtractor.extract_path_params(handler, endpoint)
      endpoint.params.any? { |p| p.name == "id" && p.param_type == "path" }.should be_true
    end

    it "does not duplicate existing path params" do
      handler = "{ const id = req.params.id; }"
      endpoint = Endpoint.new("/test/:id", "GET")
      endpoint.push_param(Param.new("id", "", "path"))
      Noir::JSRouteExtractor.extract_path_params(handler, endpoint)
      path_params = endpoint.params.select { |p| p.name == "id" && p.param_type == "path" }
      path_params.size.should eq(1)
    end
  end

  describe "extract_static_paths" do
    it "allows a comment or line break before the only static mount's arguments" do
      [" /* note */ ", "\n  ", "\t"].each do |space|
        source = "app.use#{space}('/files', express.static('public', {index: false}))"
        paths = Noir::JSRouteExtractor.extract_static_paths(source, :express, include_site: true)
        paths.size.should eq(1)
        paths.first["file_path"].should eq("public")
        paths.first["static_path"].should eq("/files")
        paths.first["handler"].should eq("express.static('public', {index: false})")
      end
    end

    it "does not invent an asset directory from a dynamic path or template text" do
      source = <<-JS
        app.use('/dynamic', express.static('files' + tenant))
        const text = `app.use('/fake', express.static('example'))`
        JS
      Noir::JSRouteExtractor.extract_static_paths(source, :express).should be_empty
    end

    it "keeps executable static calls inside template expressions" do
      source = "`text ${app.use('/files', express.static('assets'))}`"
      Noir::JSRouteExtractor.extract_static_paths(source, :express).should eq([{"static_path" => "/files", "file_path" => "assets"}])
    end

    it "extracts Express static with prefix" do
      content = "app.use('/static', express.static('public'))"
      paths = Noir::JSRouteExtractor.extract_static_paths(content)
      paths.any? { |p| p["static_path"] == "/static" && p["file_path"] == "public" }.should be_true
    end

    it "extracts Express static without prefix" do
      content = "app.use(express.static('public'))"
      paths = Noir::JSRouteExtractor.extract_static_paths(content)
      paths.any? { |p| p["static_path"] == "/" && p["file_path"] == "public" }.should be_true
    end

    it "extracts Koa-style serve" do
      content = "app.use(serve('public'))"
      paths = Noir::JSRouteExtractor.extract_static_paths(content)
      paths.any? { |p| p["static_path"] == "/" && p["file_path"] == "public" }.should be_true
    end

    it "extracts Koa mount + serve" do
      content = "app.use(mount('/assets', serve('static')))"
      paths = Noir::JSRouteExtractor.extract_static_paths(content)
      paths.any? { |p| p["static_path"] == "/assets" && p["file_path"] == "static" }.should be_true
    end

    it "returns empty for no static paths" do
      content = "app.get('/users', handler);"
      paths = Noir::JSRouteExtractor.extract_static_paths(content)
      paths.size.should eq(0)
    end

    it "skips a minified single line carrying a static-mount substring" do
      # The `.use(express.static(...))` substring passes the cheap
      # prefilter, but the minified guard must short-circuit before the
      # static-mount regexes run across a multi-KB single line (#1903).
      content = "app.use(express.static('public'));" + ("var _p=function(){return 0};" * 300)
      Noir::JSRouteExtractor.minified_content?(content).should be_true # sanity: it is minified
      Noir::JSRouteExtractor.extract_static_paths(content).size.should eq(0)
    end
  end

  describe "minified_content?" do
    it "is false for ordinary multi-line source" do
      content = <<-JS
        const express = require("express");
        const app = express();
        app.get("/users", (req, res) => res.json([]));
        JS
      Noir::JSRouteExtractor.minified_content?(content).should be_false
    end

    it "is true for a single line past the threshold (bundle signature)" do
      # One ~6 KB line, no newlines — the webpack/rollup bundle shape.
      content = "var app=e();" + ("var _pad=function(a,b){return a+b};" * 200) +
                "app.get('/x',h);"
      Noir::JSRouteExtractor.minified_content?(content).should be_true
    end

    it "is true for a multi-line bundle dominated by long lines" do
      # A few enormous lines — high average line length.
      chunk = "a" * 6000
      content = "#{chunk}\n#{chunk}\n#{chunk}\n"
      Noir::JSRouteExtractor.minified_content?(content).should be_true
    end

    it "does NOT classify a route file that merely carries one fat line" do
      # Finding #1 regression guard: a real module with many short route
      # lines plus one >5000-byte inline-JSON line must NOT be skipped —
      # its endpoints have to survive. The long line trips condition (1)
      # but the low average line length fails condition (2).
      fat = "app.post('/data', (req, res) => res.json(" + ("{\"k\":\"v\"}," * 700) + "));"
      routes = Array.new(40) { |i| "app.get('/r#{i}', (req, res) => res.send('#{i}'));" }.join("\n")
      content = "#{routes}\n#{fat}\n#{routes}\n"
      Noir::JSRouteExtractor.minified_content?(content).should be_false
    end

    it "does NOT classify a SMALL route file that carries one fat literal" do
      # The regime the average check used to get wrong: with only a handful
      # of lines, one 20 KB inline literal drags the whole-file average over
      # the threshold and every route in the module was dropped. Averaging
      # the remaining code lines instead keeps it at ~40 bytes.
      fat = "const LOGO = 'data:image/png;base64," + ("iVBORw0KGg" * 2000) + "';"
      routes = Array.new(10) { |i| "app.get('/r#{i}', (req, res) => res.send('#{i}'));" }
      content = (["const express = require('express');", "const app = express();", fat] + routes).join("\n")
      # Guard the premise: this is exactly a file the whole-file average
      # would have called a bundle.
      (content.bytesize // content.lines.size).should be >= Noir::JSRouteExtractor::MINIFIED_AVG_LINE_THRESHOLD
      Noir::JSRouteExtractor.minified_content?(content).should be_false
    end

    it "does NOT classify a three-line module built around a fat literal" do
      fat = "const KEY = '" + ("k" * 20000) + "';"
      content = "#{fat}\napp.get('/a', h);\napp.post('/b', h);\n"
      Noir::JSRouteExtractor.minified_content?(content).should be_false
    end

    it "is true for a bundle wrapped in a banner and a sourcemap trailer" do
      # The canonical `*.min.js`: one enormous line between a `/*! … */`
      # license banner and a `//# sourceMappingURL=` trailer. Neither
      # decoration is source, so setting the fat line aside must still
      # leave nothing to average — the file is a bundle.
      content = "/*! lib v1.2.3 | (c) Example | example.com/license */\n" +
                "!function(e){var app=e();" + ("var _0x=function(a,b){return a+b};" * 300) + "}(window);\n" +
                "//# sourceMappingURL=lib.min.js.map\n"
      Noir::JSRouteExtractor.minified_content?(content).should be_true
    end

    it "is true for a bundle behind a multi-line license header" do
      header = Array.new(20) { |i| " * line #{i} of a preserved @license block" }.join("\n")
      content = "/*\n#{header}\n */\n" + ("a" * 60000) + "\n"
      Noir::JSRouteExtractor.minified_content?(content).should be_true
    end

    it "is true for a single enormous line terminated by a newline" do
      # A trailing newline must not leave an empty line to average over.
      Noir::JSRouteExtractor.minified_content?(("a" * 6000) + "\n").should be_true
    end

    it "pins the default 5000-byte line boundary" do
      Noir::JSRouteExtractor.minified_content?("a" * 4999).should be_false
      Noir::JSRouteExtractor.minified_content?("a" * 5000).should be_true
    end

    it "resets the line length on each newline" do
      # Two 4999-byte lines: neither reaches the per-line threshold.
      content = ("a" * 4999) + "\n" + ("a" * 4999)
      Noir::JSRouteExtractor.minified_content?(content).should be_false
    end

    it "measures bytes, not characters (multi-byte aware)" do
      # 1667 * 3-byte '€' = 5001 bytes on one line.
      Noir::JSRouteExtractor.minified_content?("€" * 1667).should be_true
    end

    it "respects custom line and average thresholds" do
      content = "x" * 100                                                         # single 100-byte line
      Noir::JSRouteExtractor.minified_content?(content, 200).should be_false      # line threshold not met
      Noir::JSRouteExtractor.minified_content?(content, 50, 50).should be_true    # both met
      Noir::JSRouteExtractor.minified_content?(content, 50, 1000).should be_false # avg threshold not met
    end
  end

  describe "extract_routes" do
    it "returns empty for non-existent file" do
      routes = Noir::JSRouteExtractor.extract_routes("/nonexistent/file.js")
      routes.size.should eq(0)
    end

    it "skips minified bundles even when they contain route shapes" do
      # The packed `app.get('/leak', ...)` on one long line must not be
      # tokenized or extracted (issue #1903). extract_routes guards on
      # File.exists?, so write a real temp file to exercise the path.
      content = "!function(e){var app=e();" +
                ("var _0x=function(a,b){return a.concat(b)};" * 200) +
                "app.get('/leak',function(q,r){r.send('x')});}(window);"
      file = File.tempfile("bundle", ".js", &.print(content))
      begin
        routes = Noir::JSRouteExtractor.extract_routes(file.path, content)
        routes.size.should eq(0)
      ensure
        file.delete
      end
    end

    it "still extracts routes from ordinary express source" do
      content = <<-JS
        const express = require("express");
        const app = express();
        app.get("/users", (req, res) => res.json([]));
        JS
      file = File.tempfile("app", ".js", &.print(content))
      begin
        routes = Noir::JSRouteExtractor.extract_routes(file.path, content)
        routes.any? { |r| r.url == "/users" && r.method == "GET" }.should be_true
      ensure
        file.delete
      end
    end

    it "extracts a file whose only routes carry TypeScript type arguments" do
      # No `.get(` anywhere: the prefilter must still admit `.get<`.
      content = <<-TS
        import Fastify from 'fastify';
        const app = Fastify();
        app.get<{ Querystring: { q: string } }>('/typed', async () => 1);
        TS
      file = File.tempfile("typed", ".ts", &.print(content))
      begin
        routes = Noir::JSRouteExtractor.extract_routes(file.path, content)
        routes.map { |r| "#{r.method} #{r.url}" }.should eq(["GET /typed"])
      ensure
        file.delete
      end
    end

    it "extracts HTTP QUERY routes in express source" do
      content = <<-JS
        const express = require("express");
        const app = express();
        const router = express.Router();
        app.query("/search", (req, res) => res.json([]));
        router.query("/items", (req, res) => res.json([]));
        app.route("/filter").query((req, res) => res.json([]));
        JS
      file = File.tempfile("app", ".js", &.print(content))
      begin
        routes = Noir::JSRouteExtractor.extract_routes(file.path, content)
        routes.any? { |r| r.url == "/search" && r.method == "QUERY" }.should be_true
        routes.any? { |r| r.url == "/items" && r.method == "QUERY" }.should be_true
        routes.any? { |r| r.url == "/filter" && r.method == "QUERY" }.should be_true
      ensure
        file.delete
      end
    end

    it "writes a RegExp literal route as its pattern, kind regex, and a plain one as its path" do
      content = <<-'JS'
        const express = require("express");
        const app = express();
        const router = express.Router();
        router.get(/^\/(?:(_\w+))\/(?:(\d+))$/i, (req, res) => res.json({}));
        router.get(/.*fly$/, (req, res) => res.json({}));
        router.get(/^\/health$/, (req, res) => res.json({}));
        app.use("/api", router);
        JS
      file = File.tempfile("app", ".js", &.print(content))
      begin
        routes = Noir::JSRouteExtractor.extract_routes(file.path, content)
        routes.map { |r| {r.url, r.kind} }.sort!.should eq([{"/api/(?:(_\\w+))/(?:(\\d+))", "regex"}, {"/api/.*fly", "regex"}, {"/api/health", ""}])
      ensure
        file.delete
      end
    end
  end

  describe "test_stub_only?" do
    it "skips files importing pretender without an HTTP server lib" do
      content = <<-JS
        import Pretender from "pretender";
        const server = new Pretender();
        server.get("/api/users", () => [200, {}, "[]"]);
        JS
      Noir::JSRouteExtractor.test_stub_only?("/app/tests/user-test.js", content).should be_true
    end

    it "keeps the file when express is also imported (lenient path-marker route)" do
      # Library + the lenient TEST_STUB_PATH_MARKERS honor an
      # HTTP-server-import exemption so legit test-server harnesses
      # keep their routes. `/dist/` is part of the lenient set
      # (bundled output paths) — it triggers the path-marker code
      # path but the exemption keeps it scanned when an HTTP server
      # lib is imported. Strict markers like `/cypress/` and `/e2e/`
      # skip unconditionally and are covered by separate specs.
      content = <<-JS
        import express from "express";
        import Pretender from "pretender";
        const app = express();
        app.get("/api/users", (req, res) => res.json([]));
        JS
      Noir::JSRouteExtractor.test_stub_only?(
        "/app/dist/server-bundle.js",
        content
      ).should be_false
    end

    it "skips files importing fetch-mock without an HTTP server lib" do
      # `fetchMock.get(pattern, response)` is the same shape as a route
      # registration, so Superset's client test setup reported its glob
      # patterns as Express routes: `GET /glob:*api/v1/security/csrf_token/*`.
      content = <<-JS
        import fetchMock from 'fetch-mock';
        import { SupersetClient } from '@superset-ui/core';

        export default function setupClientForTest() {
          fetchMock.get('glob:*api/v1/security/csrf_token/*', { result: '1234' });
        }
        JS
      Noir::JSRouteExtractor.test_stub_only?(
        "/app/packages/core/test/query/api/setupClientForTest.ts",
        content
      ).should be_true
    end

    it "skips strict-filename test markers unconditionally" do
      # Filenames like `foo.test.ts` / `bar.e2e-spec.ts` never
      # define real routes — even when the file imports an HTTP
      # server lib for type-only references (NestJS e2e style).
      content = <<-JS
        import { NestExpressApplication } from "@nestjs/platform-express";
        import request from "supertest";
        await request(app).get("/api/users");
        JS
      Noir::JSRouteExtractor.test_stub_only?(
        "/app/src/users/users.controller.e2e-spec.ts",
        content
      ).should be_true
    end

    it "skips pretender helpers by path even without import markers" do
      content = <<-JS
        export default function (helper) {
          this.post("/presence/update", () => helper.response(200, {}));
        }
        JS
      Noir::JSRouteExtractor.test_stub_only?(
        "/app/frontend/tests/helpers/presence-pretender.js",
        content
      ).should be_true
    end

    it "leaves non-test files untouched" do
      content = <<-JS
        const express = require("express");
        const app = express();
        app.get("/api/users", (req, res) => res.json([]));
        JS
      Noir::JSRouteExtractor.test_stub_only?("/app/src/server.js", content).should be_false
    end

    # `-test.`/`-spec.` are ordinary words in router names: an A/B-test
    # router or an API-spec router importing express is production code.
    it "keeps hyphen-named production routers that import an HTTP server" do
      content = <<-JS
        const express = require('express');
        const router = express.Router();
        router.post('/assign', (req, res) => res.json({}));
        module.exports = router;
        JS
      Noir::JSRouteExtractor.test_stub_only?("/app/routes/ab-test.js", content).should be_false
      Noir::JSRouteExtractor.test_stub_only?("/app/routes/api-spec.js", content).should be_false
    end

    it "still skips hyphen-named test suites that import express" do
      content = <<-JS
        const express = require('express');
        const request = require('supertest');
        describe('users', () => {
          it('lists', () => request(app).get('/users').expect(200));
        });
        JS
      Noir::JSRouteExtractor.test_stub_only?("/app/test/users-test.js", content).should be_true
    end

    it "skips Jest-style test files by name" do
      content = <<-JS
        import request from "supertest";
        describe("users", () => {
          it("works", async () => {
            await request(app).get("/api/users").expect(200);
          });
        });
        JS
      Noir::JSRouteExtractor.test_stub_only?(
        "/app/packages/cli/test/integration/users.controller.test.ts",
        content
      ).should be_true
    end

    it "skips files under /__tests__/ directories" do
      content = <<-JS
        await client.get("/foo");
        JS
      Noir::JSRouteExtractor.test_stub_only?(
        "/app/src/modules/data-table/__tests__/data-table.controller.test.ts",
        content
      ).should be_true
    end

    it "skips Cypress e2e specs" do
      content = <<-JS
        /// <reference types="cypress" />
        describe("login", () => {
          cy.request("POST", "/api/login");
        });
        JS
      Noir::JSRouteExtractor.test_stub_only?(
        "/app/e2e-tests/cypress/tests/login_spec.ts",
        content
      ).should be_true
    end

    it "skips Playwright e2e specs" do
      content = <<-JS
        import { test, expect } from "@playwright/test";
        test("ping", async ({ request }) => {
          await request.get("/api/health");
        });
        JS
      Noir::JSRouteExtractor.test_stub_only?(
        "/app/tests/e2e/health.spec.ts",
        content
      ).should be_true
    end

    it "skips supertest harnesses that don't otherwise look like tests" do
      # Regression: expressjs/express keeps its supertest suites under
      # `test/`/`test/acceptance/` with plain `*.js` filenames (e.g.
      # `app.router.js`, `acceptance/web-service.js`). None match the
      # `.test.`/`.spec.` filename convention or a TEST_STUB_PATH_MARKER,
      # and they `require('../')` instead of literal `'express'`, so
      # without a supertest marker the test client's
      # `request(app).get('/api/users?api-key=foo')` chain leaks through
      # as a route.
      content = <<-JS
        var request = require('supertest')
          , app = require('../../examples/web-service');

        describe('web-service', function(){
          it('responds', function(done){
            request(app).get('/api/users?api-key=foo').expect(200, done);
          })
        })
        JS
      Noir::JSRouteExtractor.test_stub_only?(
        "/app/test/acceptance/web-service.js",
        content
      ).should be_true
    end

    it "keeps supertest-using files that also import the real server lib" do
      # Exemption guard: a regular project file that imports both
      # supertest and express should still scan — the `app.get(...)`
      # registrations are real, and the supertest call sits next to
      # them only because the file boots its own test harness.
      content = <<-JS
        import express from "express";
        import request from "supertest";
        const app = express();
        app.get("/api/users", (req, res) => res.json([]));
        request(app).get("/api/users").expect(200);
        JS
      Noir::JSRouteExtractor.test_stub_only?(
        "/app/src/server.js",
        content
      ).should be_false
    end

    it "skips Ember mirage stub-server configs by /mirage/ path" do
      # Regression: TryGhost/Ghost's `ghost/admin/mirage/config/*.js`
      # files configure an Ember mirage stub server. `server.get(...)`
      # / `server.post(...)` are mock-server handlers, not real
      # Express routes — Ghost alone parks ~53 phantom endpoints
      # here.
      content = <<-JS
        import {paginatedResponse} from '../utils';
        export default function mockOffers(server) {
          server.post('/offers/');
          server.get('/offers/', paginatedResponse('offers'));
        }
        JS
      Noir::JSRouteExtractor.test_stub_only?(
        "/app/ghost/admin/mirage/config/offers.js",
        content
      ).should be_true
    end

    it "skips e2e helper mock servers by /e2e/ path" do
      content = <<-TS
        import express from "express";
        const app = express();
        app.get("/v1/products/:id", (req, res) => res.json({}));
        TS
      Noir::JSRouteExtractor.test_stub_only?(
        "/app/e2e/helpers/services/stripe/fake-stripe-server.ts",
        content
      ).should be_true
    end

    it "skips files using other HTTP-client libs (got, purest, ky, ...)" do
      # Regression: Strapi's `providers-registry.js` uses `purest`
      # for OAuth provider calls — `discord.get('users/@me')` is an
      # outbound API call, not a Koa route. The same pattern shows
      # up across the Node ecosystem with got, ky, superagent,
      # node-fetch, ofetch, undici, request — none of these libs
      # are ever used to register routes.
      content = <<-JS
        const purest = require('purest');
        const discord = purest({ provider: 'discord' });
        discord.get('users/@me');
        JS
      Noir::JSRouteExtractor.test_stub_only?(
        "/app/src/providers.js",
        content
      ).should be_true
    end

    it "skips axios-only HTTP-client files" do
      # Regression: mastodon `app/javascript/entrypoints/public.tsx`
      # chains `axios.get('/api/v1/accounts/lookup', { params: ... })`
      # — a browser-side AJAX call, not an Express route. axios is
      # almost exclusively used to make outbound HTTP calls, so its
      # presence alongside `.get(`/`.post(` shapes is a strong signal
      # the file isn't a server.
      content = <<-TS
        import axios from "axios";
        axios.get("/api/v1/foo", { params: { x: 1 } });
        TS
      Noir::JSRouteExtractor.test_stub_only?(
        "/app/src/api/client.ts",
        content
      ).should be_true
    end

    it "keeps axios files that also import a real HTTP server lib" do
      # Exemption guard: a real backend that uses axios internally for
      # outbound calls should still scan when it also imports
      # express/fastify/...
      content = <<-JS
        import express from "express";
        import axios from "axios";
        const app = express();
        app.get("/proxy", async (req, res) => {
          const data = await axios.get("https://upstream");
          res.json(data.data);
        });
        JS
      Noir::JSRouteExtractor.test_stub_only?(
        "/app/src/server.js",
        content
      ).should be_false
    end

    it "skips files under Rails Webpacker app/javascript/" do
      # Regression: Mastodon's redux action modules under
      # `app/javascript/mastodon/actions/*.js` use `api().get('/url')`
      # via a local axios wrapper. The `axios` filename hint doesn't
      # fire because the wrapper hides the import, but the
      # `app/javascript/` path marker is unambiguous on Rails-with-
      # Webpacker layouts.
      content = <<-JS
        import api from "../api";
        api().get("/api/v1/accounts/lookup");
        JS
      Noir::JSRouteExtractor.test_stub_only?(
        "/app/javascript/mastodon/actions/accounts.js",
        content
      ).should be_true
    end

    it "skips .test-d.ts type-only test files" do
      # Regression: fastify/fastify's `test/types/*.test-d.ts` files
      # register sample routes purely to assert their inferred typings.
      # The `.test.`/`.spec.`/`-test.`/`-spec.` markers don't catch the
      # `.test-d.` suffix that tsd / expect-type use for type-test
      # files, so the JSParser was happy to emit every shape as a
      # route.
      content = <<-TS
        import fastify from "fastify";
        const app = fastify();
        app.get("/typed", { schema: {} }, (req, reply) => reply.send({}));
        app.post("/typed", (req, reply) => reply.send({}));
        TS
      Noir::JSRouteExtractor.test_stub_only?(
        "/app/test/types/schema.test-d.ts",
        content
      ).should be_true
    end

    it "skips bundled dist/ output files" do
      content = <<-JS
        // webpack bundle output with thousands of .get( / .post( noise
        app.get("/x");
        JS
      Noir::JSRouteExtractor.test_stub_only?(
        "/app/.github/actions/check-results/dist/index.js",
        content
      ).should be_true
    end

    it "skips browser scripts under public/ without a server import" do
      # Regression #1903: `apps/*/public/lib/*.js` browser bundles
      # carry `app.get(...)`-shaped calls but are static output, never
      # route registrations. No express import → no exemption.
      content = <<-JS
        const app = window.__bus;
        app.get("/public-leak", (q, r) => r.render());
        JS
      Noir::JSRouteExtractor.test_stub_only?(
        "/repo/apps/web/public/lib/widget.js",
        content
      ).should be_true
    end

    it "keeps public/ files that genuinely import a server lib" do
      # Exemption guard: the rare hand-written SSR entrypoint that lives
      # under public/ and actually runs express should still scan.
      content = <<-JS
        import express from "express";
        const app = express();
        app.get("/real", (req, res) => res.json([]));
        JS
      Noir::JSRouteExtractor.test_stub_only?(
        "/repo/apps/web/public/server.js",
        content
      ).should be_false
    end

    it "skips Apollo RESTDataSource outbound clients" do
      # Regression #1903: generated BFF data sources extend
      # RESTDataSource and call `this.get('/x')` / `this.post('/y')` as
      # OUTBOUND requests. The `@apollo/datasource-rest` import marks
      # them as clients, not servers.
      content = <<-TS
        import { RESTDataSource } from "@apollo/datasource-rest";
        export class UsersAPI extends RESTDataSource {
          getUser(id: string) { return this.get(`/users/${id}`); }
          createUser(b: object) { return this.post("/users", { body: b }); }
        }
        TS
      Noir::JSRouteExtractor.test_stub_only?(
        "/repo/packages/bff/src/UsersDataSource.ts",
        content
      ).should be_true
    end

    it "also recognizes the legacy apollo-datasource-rest package name" do
      content = <<-JS
        const { RESTDataSource } = require("apollo-datasource-rest");
        class API extends RESTDataSource {
          getThing() { return this.get("/thing"); }
        }
        JS
      Noir::JSRouteExtractor.test_stub_only?(
        "/repo/src/datasources/thing.js",
        content
      ).should be_true
    end

    it "keeps a file importing both a data source lib and a real server lib" do
      # Precedence guard: the HTTP-server-import exemption wins, so a
      # file that imports @apollo/datasource-rest AND express is still
      # scanned (its app.get(...) registrations are real).
      content = <<-TS
        import express from "express";
        import { RESTDataSource } from "@apollo/datasource-rest";
        const app = express();
        app.get("/real", (req, res) => res.json([]));
        TS
      Noir::JSRouteExtractor.test_stub_only?(
        "/repo/src/server.ts",
        content
      ).should be_false
    end
  end

  describe "strip_js_comments" do
    it "keeps a leading regex character class from opening a comment" do
      source = "/[//]/.test(value); // gone\napp.get('/live', handler)"
      stripped = Noir::JSRouteExtractor.strip_js_comments(source)
      stripped.should contain("/[//]/.test(value)")
      stripped.should contain("app.get('/live', handler)")
      stripped.should_not contain("gone")
    end

    it "ends line comments at every ECMAScript line terminator in JS and TS" do
      {"\n", "\r", "\r\n", "\u2028", "\u2029"}.each do |terminator|
        {"app.get('/live', h);", "@Get('/live')"}.each do |route|
          source = "// app.get('/ghost', h);#{terminator}#{route}"
          stripped = Noir::JSRouteExtractor.strip_js_comments(source)
          stripped.should_not contain("/ghost")
          stripped.should contain(route)
          stripped.size.should eq(source.size)
          stripped.should contain(terminator)
        end
      end
    end

    it "keeps blanking comments after a regex literal containing a quote" do
      # `str.replace(/'/g, "&#39;")` used to leave the scanner inside a
      # string for the rest of the file, so the commented-out decorator
      # below survived and was reported as a live endpoint.
      content = <<-TS
        escape(str: string) { return str.replace(/'/g, "&#39;"); }

        // @Get('legacy-removed')
        @Post('create')
        TS

      stripped = Noir::JSRouteExtractor.strip_js_comments(content)
      stripped.should_not contain("legacy-removed")
      stripped.should contain("@Post('create')")
    end

    it "does not open a comment from a '/*' inside a string" do
      # Mirror image of the case above: with the state inverted, the `/*`
      # in a plain string literal started a block comment that blanked
      # every route below it.
      content = <<-TS
        escape(str) { return str.replace(/'/g, '&#39;'); }
        const blockOpen = '/*';
        @Get('list')
        @Post('create')
        TS

      stripped = Noir::JSRouteExtractor.strip_js_comments(content)
      stripped.should contain("@Get('list')")
      stripped.should contain("@Post('create')")
    end

    it "keeps a '//' inside a regex character class out of comment state" do
      content = "const sep = /[//]/; app.get('/kept', h);"

      stripped = Noir::JSRouteExtractor.strip_js_comments(content)
      stripped.should contain("app.get('/kept', h);")
    end

    it "preserves length and newline positions" do
      content = <<-JS
        const re = /a'b/;
        // gone
        app.get('/x', h);
        JS

      stripped = Noir::JSRouteExtractor.strip_js_comments(content)
      stripped.size.should eq(content.size)
      stripped.count('\n').should eq(content.count('\n'))
    end

    it "resyncs at end of line when a '/' is misjudged as a regex" do
      # `</p>` looks like a regex opening after '<'. Bounding the state to
      # one line keeps that misjudgement from eating the rest of the file.
      content = <<-JSX
        const el = <p>a</p>;
        // gone
        app.get('/x', h);
        JSX

      stripped = Noir::JSRouteExtractor.strip_js_comments(content)
      stripped.should contain("app.get('/x', h);")
      stripped.should_not contain("gone")
    end

    it "does not open a string at an apostrophe in JSX text" do
      content = <<-JSX
        const el = <p>We don't track you</p>;
        // gone
        app.get('/x', h);
        JSX

      stripped = Noir::JSRouteExtractor.strip_js_comments(content)
      stripped.should contain("app.get('/x', h);")
      stripped.should_not contain("gone")
    end

    it "keeps an http(s) URL in JSX text and still blanks real comments" do
      content = "const el = <p>Docs at https://hono.dev</p>; // gone\napp.get('/x', h);"

      stripped = Noir::JSRouteExtractor.strip_js_comments(content)
      stripped.should contain("https://hono.dev</p>;")
      stripped.should_not contain("gone")
    end

    it "ends a stray string at the newline" do
      content = "const el = <p>'quoted</p>;\n// gone\napp.get('/x', h);"

      stripped = Noir::JSRouteExtractor.strip_js_comments(content)
      stripped.should_not contain("gone")
    end
  end
  describe "line_for_char_pos" do
    it "resolves a char index on non-ASCII content" do
      # `to_slice` is byte-indexed; feeding it a char index straight from
      # the lexer under-counted newlines once the file held any multi-byte
      # character, so routes reported a line from earlier in the file.
      content = "// 주석 — 설명\nconst a = 1;\napp.get('/x', h);\n"
      pos = content.index("app").should_not be_nil

      Noir::JSRouteExtractor.line_for_char_pos(content, pos).should eq(3)
      Noir::JSRouteExtractor.line_for_char_pos(content, 0).should eq(1)
    end

    it "resolves a char index on ASCII content" do
      content = "a\nb\nc"
      Noir::JSRouteExtractor.line_for_char_pos(content, 4).should eq(3)
    end

    it "reports the right route line below a non-ASCII literal" do
      content = <<-JS
        const express = require('express');
        const app = express();

        const 메시지 = '안녕하세요 여러분 반갑습니다 오늘도 좋은 하루 되세요';

        app.get('/users', (req, res) => res.json({ m: 메시지 }));

        app.listen(3000);

        app.post('/items', (req, res) => res.json({}));
        JS

      file = File.tempfile("noir_js_route", ".js")
      begin
        File.write(file.path, content)
        endpoints = Noir::JSRouteExtractor.extract_routes(file.path, content)
        lines = endpoints.to_h { |e| {"#{e.method} #{e.url}", e.details.code_paths.first.line} }
        lines["GET /users"].should eq(6)
        lines["POST /items"].should eq(10)
      ensure
        file.delete
      end
    end
  end

  describe "routes after JSX text with an apostrophe" do
    it "keeps every route and handler param below it" do
      content = <<-JS
        app.get('/about', (c) => {
          const name = c.req.query('name')
          return c.html(<p>We don't track you, {name}</p>)
        })

        app.post('/submit', async (c) => {
          const token = c.req.header('X-Token')
          return c.text('ok')
        })
        JS
      file = File.tempfile("noir_js_jsx", ".tsx")
      begin
        File.write(file.path, content)
        endpoints = Noir::JSRouteExtractor.extract_routes(file.path, content)
        endpoints.map { |e| {e.method, e.url, e.params.map(&.name)} }.uniq!.should eq([
          {"GET", "/about", ["name"]},
          {"POST", "/submit", ["X-Token"]},
        ])
      ensure
        file.delete
      end
    end
  end

  describe "handler params" do
    it "reads each chained route() verb's own handler and line" do
      filler = "x" * 300
      content = <<-JS
        app.route('/products')
          .get(function (req, res) {
            const category = req.query.category;
            res.json({ category, pad: '#{filler}' });
          })
          .post(function (req, res) {
            const title = req.body.title;
            const auth = req.headers['authorization'];
            res.json({ title, auth });
          });
        JS
      file = File.tempfile("noir_js_chain", ".js")
      begin
        File.write(file.path, content)
        endpoints = Noir::JSRouteExtractor.extract_routes(file.path, content)
        get = endpoints.find! { |e| e.method == "GET" }
        post = endpoints.find! { |e| e.method == "POST" }
        get.details.code_paths.first.line.should eq(2)
        get.params.map(&.name).should eq(["category"])
        post.details.code_paths.first.line.should eq(6)
        post.params.map { |p| {p.name, p.param_type} }.should eq([{"title", "json"}, {"authorization", "header"}])
      ensure
        file.delete
      end
    end

    it "reads expression-bodied arrow handlers without taking a nested arrow" do
      content = <<-JS
        app.get('/concise', (req, res) => res.json({ q: req.query.q }));
        app.get('/nested', (req, res) => res.json(req.query.ids.map((id) => id + req.query.sep)));
        app.get('/mw', (req, res, next) => next(), (req, res) => res.send(req.body.name));
        JS
      file = File.tempfile("noir_js_concise", ".js")
      begin
        File.write(file.path, content)
        params = Noir::JSRouteExtractor.extract_routes(file.path, content).to_h do |e|
          {e.url, e.params.map(&.name)}
        end
        params["/concise"].should eq(["q"])
        params["/nested"].should eq(["ids", "sep"])
        params["/mw"].should eq(["name"])
      ensure
        file.delete
      end
    end

    it "extracts destructured request parameters from signature" do
      content = <<-JS
        app.post('/sig-nested', ({ body: { title, count } }, res) => res.json({ title, count }));
        app.get('/sig-alias', ({ query, headers }, res) => res.send(query.keyword + headers.authorization));
        app.get('/sig-path/:fileId', ({ params }, res) => res.send(params.fileId));
        app.get('/sig-cookies', ({ cookies: { token } }, res) => res.send(token));
        JS
      file = File.tempfile("noir_js_sig_destruct", ".js")
      begin
        File.write(file.path, content)
        routes = Noir::JSRouteExtractor.extract_routes(file.path, content)
        by_url = routes.to_h { |e| {e.url, e.params.map { |p| {p.name, p.param_type} }} }

        by_url["/sig-nested"].should eq([{"title", "json"}, {"count", "json"}])
        by_url["/sig-alias"].should eq([{"keyword", "query"}, {"authorization", "header"}])
        by_url["/sig-path/:fileId"].should eq([{"fileId", "path"}])
        by_url["/sig-cookies"].should eq([{"token", "cookie"}])
      ensure
        file.delete
      end
    end

    it "extracts destructured variable declarations and optional chaining" do
      content = <<-JS
        app.post('/destruct-vars', (req, res) => {
          const { id } = req.params;
          const { auth } = req.headers;
          const { token } = req.cookies;
          const message = req.body?.messages;
          const field = req.query?.fields;
          res.json({ id, auth, token, message, field });
        });
        JS
      file = File.tempfile("noir_js_opt_chain", ".js")
      begin
        File.write(file.path, content)
        route = Noir::JSRouteExtractor.extract_routes(file.path, content).first
        route.params.map { |p| {p.name, p.param_type} }.should eq([
          {"messages", "json"},
          {"fields", "query"},
          {"auth", "header"},
          {"token", "cookie"},
          {"id", "path"},
        ])
      ensure
        file.delete
      end
    end
  end

  describe "guard definitions and inline closures" do
    it "marks expressjwt concise arrow as guard and empties callees" do
      source = <<-JS
        export const denyAll = () => expressJwt({ secret: '' + Math.random() } as any);
        export const isAuthorized = () => expressJwt({ secret: 'sec' });
        JS
      file = File.tempfile("noir_guard_defs", ".js")
      begin
        File.write(file.path, source)
        deny_handler = Handler.new("denyAll", file.path, 1)
        deny_facts = Noir::JSRouteExtractor.handler_definition_facts(deny_handler, true).should_not be_nil
        deny_facts.guard.should be_true
        deny_facts.callees.should be_empty

        auth_handler = Handler.new("isAuthorized", file.path, 2)
        auth_facts = Noir::JSRouteExtractor.handler_definition_facts(auth_handler, true).should_not be_nil
        auth_facts.guard.should be_true
        auth_facts.callees.should be_empty
      ensure
        file.delete
      end
    end

    it "reads inline closure facts for mounts" do
      serving = "(req, res) => res.status(200).send('OK')"
      facts = Noir::JSRouteExtractor.inline_closure_facts(serving, "/fake/path.js", 1, true).should_not be_nil
      facts.responds.should be_true

      mw = "(req, res, next) => next()"
      mw_facts = Noir::JSRouteExtractor.inline_closure_facts(mw, "/fake/path.js", 1, true).should_not be_nil
      mw_facts.responds.should be_false

      err = "(err, req, res, next) => res.status(500).send(err)"
      err_facts = Noir::JSRouteExtractor.inline_closure_facts(err, "/fake/path.js", 1, true)
      err_facts.should be_nil
    end
  end

  describe "large files" do
    # Every route used to index the file by CHAR offset (`content[i, n]`,
    # `index(str, offset)`, `.chars` per brace match), which walks from byte 0
    # on non-ASCII content and from 0 for `index(String, offset)` even on
    # ASCII: 2000 routes plus one 'é' took ~13s in a release build.
    it "stays linear with a non-ASCII char and keeps params and lines" do
      n = 4000
      content = String.build do |io|
        io << "// café\nconst app = express();\n"
        n.times { |i| io << "app.get('/r#{i}', (req, res) => { const v = req.query.q#{i}; res.send('é' + v); });\n" }
      end
      file = File.tempfile("noir_js_large", ".js")
      begin
        File.write(file.path, content)
        endpoints = [] of Endpoint
        elapsed = Time.measure { endpoints = Noir::JSRouteExtractor.extract_routes(file.path, content) }
        elapsed.should be < 3.seconds
        endpoints.size.should eq(n)
        last = endpoints.find! { |e| e.url == "/r#{n - 1}" }
        last.details.code_paths.first.line.should eq(n + 2)
        last.params.map(&.name).should eq(["q#{n - 1}"])
      ensure
        file.delete
      end
    end
  end

  describe "string_constants" do
    it "reads object-literal members as NAME.key" do
      constants = Noir::JSRouteExtractor.string_constants(%(const prefix = '/x';\nexport const routes = Object.freeze({ prefix, v: `${prefix}/v`, n: { d: '/d' } });\n))
      constants["routes.prefix"].should eq("/x")
      constants["routes.v"].should eq("/x/v")
      constants.has_key?("routes.n").should be_false
    end

    it "stays linear on many unclosed object literals" do
      timed = ->(n : Int32) do
        source = "const a = { x: `${y}`,\n" * n
        started = Time.instant
        Noir::JSRouteExtractor.string_constants(source)
        Time.instant - started
      end
      timed.call(500)
      small = timed.call(2_000)
      large = timed.call(16_000)
      # 8x the input: quadratic would be ~64x.
      (large / small).should be < 24
    end
  end
end
