require "../../spec_helper"
require "../../../src/miniparsers/js_http_route_extractor"
require "file_utils"

describe Noir::JSHttpRouteExtractor do
  it "preserves Unicode whitespace after Fetch query string keys" do
    endpoint = Endpoint.new("/items", "GET")
    Noir::JSHttpRouteExtractor.extract_fetch_request_params("req.query['café'\u00a0];", endpoint)
    endpoint.params.map(&.name).should eq(["café"])
  end

  it "keeps Fetch query keys aligned with shared escaped request reads" do
    source = %q(req.query['\qterm']; req.query['na\u006de'];)
    endpoint = Endpoint.new("/items", "GET")
    Noir::JSRouteExtractor.extract_request_params(source, endpoint, {"query"})
    Noir::JSHttpRouteExtractor.extract_fetch_request_params(source, endpoint)
    endpoint.params.map { |param| {param.param_type, param.name} }.uniq!.sort!
      .should eq([{"query", "name"}, {"query", "qterm"}])
  end

  describe ".source_file?" do
    it "identifies JS/TS source files" do
      Noir::JSHttpRouteExtractor.source_file?("server.js").should be_true
      Noir::JSHttpRouteExtractor.source_file?("server.ts").should be_true
      Noir::JSHttpRouteExtractor.source_file?("server.cts").should be_true
      Noir::JSHttpRouteExtractor.source_file?("README.md").should be_false
    end
  end

  describe ".extract" do
    it "extracts endpoints from node:http createServer" do
      code = <<-JS
        const http = require('http');
        const server = http.createServer((req, res) => {
          if (req.url === '/api/users' && req.method === 'GET') {
            res.end('users');
          } else if (req.url === '/api/posts' && req.method === 'POST') {
            res.end('posts');
          }
        });
        JS

      endpoints = Noir::JSHttpRouteExtractor.extract("app.js", code)
      endpoints.size.should eq(2)
      endpoints.any? { |e| e.url == "/api/users" && e.method == "GET" }.should be_true
      endpoints.any? { |e| e.url == "/api/posts" && e.method == "POST" }.should be_true
    end

    it "extracts HTTP QUERY routes from if conditions with body params" do
      code = <<-JS
        const http = require('node:http');
        const server = http.createServer((req, res) => {
          if (req.method === 'QUERY' && req.url === '/api/items/search') {
            let body = '';
            req.on('data', chunk => { body += chunk; });
            req.on('end', () => {
              const { query, limit } = JSON.parse(body);
              res.end(JSON.stringify({ query, limit }));
            });
          }
        });
        JS

      endpoints = Noir::JSHttpRouteExtractor.extract("app.js", code)
      endpoints.size.should eq(1)
      ep = endpoints.first
      ep.url.should eq("/api/items/search")
      ep.method.should eq("QUERY")
      ep.params.map(&.name).should eq(["query", "limit"])
      ep.params.map(&.param_type).should eq(["json", "json"])
    end

    it "extracts HTTP QUERY routes from switch statements" do
      code = <<-JS
        const http = require('http');
        const server = http.createServer((req, res) => {
          const url = new URL(req.url, 'http://localhost');
          switch (req.method) {
            case 'QUERY':
              if (url.pathname === '/search') {
                const { filter } = JSON.parse('{}');
                res.end(filter);
              }
              break;
          }
        });
        JS

      endpoints = Noir::JSHttpRouteExtractor.extract("server.js", code)
      endpoints.size.should eq(1)
      ep = endpoints.first
      ep.url.should eq("/search")
      ep.method.should eq("QUERY")
      ep.params.map(&.name).should eq(["filter"])
      ep.params.map(&.param_type).should eq(["json"])
    end

    it "scopes a brace-less verb test to its path block, without sibling verbs" do
      code = <<-JS
        const http = require('node:http');
        http.createServer((req, res) => {
          const url = new URL(req.url, 'http://localhost');
          const trace = req.headers['x-trace'];
          if (url.pathname === '/login') {
            return res.end(url.searchParams.get('redirect'));
          }
          if (url.pathname === '/items') {
            const tenant = url.searchParams.get('tenant');
            if (req.method === 'DELETE') return res.end('deleted');
            if (req.method === 'POST') return res.end(req.headers['x-idempotency-key']);
          }
        });
        JS

      endpoints = Noir::JSHttpRouteExtractor.extract("app.js", code)
      names = ->(method : String) { endpoints.find! { |e| e.url == "/items" && e.method == method }.params.map(&.name).sort! }
      names.call("DELETE").should eq(["tenant", "x-trace"])
      names.call("POST").should eq(["tenant", "x-idempotency-key", "x-trace"])
    end

    it "scales path-only branches without searching irrelevant regions" do
      count = 5000
      branches = String.build do |io|
        count.times do |index|
          io << "if (url.pathname === '/r#{index}') { res.end('ok'); }\n"
        end
      end
      content = "const http = require('http');\nhttp.createServer((req, res) => {\n  const url = new URL(req.url);\n#{branches}});\n"

      endpoints = [] of Endpoint
      elapsed = Time.measure { endpoints = Noir::JSHttpRouteExtractor.extract("server.js", content) }

      endpoints.size.should eq(count)
      endpoints.last.url.should eq("/r#{count - 1}")
      elapsed.should be < 5.seconds
    end

    it "resolves many nested paths to their containing method regions" do
      count = 5000
      branches = String.build do |io|
        count.times do |index|
          method = index.even? ? "GET" : "POST"
          io << "switch (req.method) { case '#{method}': if (url.pathname === '/r#{index}') { res.end('ok'); } break; }\n"
        end
      end
      content = "const http = require('http');\nhttp.createServer((req, res) => {\n  const url = new URL(req.url);\n#{branches}});\n"

      endpoints = [] of Endpoint
      elapsed = Time.measure { endpoints = Noir::JSHttpRouteExtractor.extract("server.js", content) }

      endpoints.size.should eq(count)
      endpoints.first.method.should eq("GET")
      endpoints.last.method.should eq("POST")
      elapsed.should be < 10.seconds
    end

    it "scopes many method checks to their matching path cases" do
      count = 5000
      cases = String.build do |io|
        count.times do |index|
          method = index.even? ? "GET" : "POST"
          io << "case '/r#{index}': if (req.method === '#{method}') { res.end('ok'); } break;\n"
        end
      end
      content = "const http = require('http');\nhttp.createServer((req, res) => {\n  const url = new URL(req.url);\n  switch (url.pathname) {\n#{cases}  }\n});\n"

      endpoints = [] of Endpoint
      elapsed = Time.measure { endpoints = Noir::JSHttpRouteExtractor.extract("server.js", content) }

      endpoints.size.should eq(count)
      endpoints.find! { |endpoint| endpoint.url == "/r4999" }.method.should eq("POST")
      elapsed.should be < 10.seconds
    end

    it "scales URLPattern tests across many route branches" do
      count = 5000
      routes = String.build do |io|
        count.times do |index|
          io << "const pattern#{index} = new URLPattern({ pathname: '/r#{index}' });\n"
          io << "if (pattern#{index}.test(req.url)) { res.end('ok'); }\n"
        end
      end
      content = "const http = require('http');\nhttp.createServer((req, res) => {\n#{routes}});\n"

      endpoints = [] of Endpoint
      elapsed = Time.measure { endpoints = Noir::JSHttpRouteExtractor.extract("server.js", content) }

      endpoints.size.should eq(count)
      endpoints.last.url.should eq("/r#{count - 1}")
      elapsed.should be < 10.seconds
    end

    it "scales URLPattern exec aliases across many branches" do
      count = 5000
      routes = String.build do |io|
        count.times do |index|
          io << "const pattern#{index} = new URLPattern({ pathname: '/r#{index}' });\n"
          io << "const match#{index} = pattern#{index}.exec(req.url);\n"
          io << "if (match#{index}) { res.end('ok'); }\n"
        end
      end
      content = "const http = require('http');\nhttp.createServer((req, res) => {\n#{routes}});\n"

      endpoints = [] of Endpoint
      elapsed = Time.measure { endpoints = Noir::JSHttpRouteExtractor.extract("server.js", content) }

      endpoints.size.should eq(count)
      endpoints.last.url.should eq("/r#{count - 1}")
      elapsed.should be < 10.seconds
    end

    it "finds a named handler declared with a non-ASCII type annotation" do
      # The handler offset was computed as `match.begin(0) + match[0].bytesize`,
      # mixing a char index with a byte length. Any multi-byte character in
      # the declaration pushed the offset past the handler body and the
      # route disappeared entirely.
      code = <<-TS
        import { createServer } from 'node:http';

        const handler: 요청핸들러 = function (req, res) {
          if (req.url === '/api/status' && req.method === 'GET') {
            res.end('ok');
          }
        };

        createServer(handler).listen(3000);
        TS

      endpoints = Noir::JSHttpRouteExtractor.extract("server.ts", code)
      endpoints.map { |e| {e.method, e.url} }.should eq([{"GET", "/api/status"}])
    end

    it "resolves routes through dollar-prefixed request aliases" do
      code = <<-JS
        const http = require('http');
        http.createServer(($req, res) => {
          const method = $req.method;
          const target = $req.url;
          if (method === 'GET' && target === '/dollar') res.end('ok');
        });
        JS

      endpoints = Noir::JSHttpRouteExtractor.extract("server.js", code)
      endpoints.map { |endpoint| {endpoint.method, endpoint.url} }.should eq([{"GET", "/dollar"}])
    end

    it "resolves URLPattern paths through local string constants" do
      code = <<-JS
        const http = require('http');
        const userPath = '/api/users/:id';
        const userPattern = new URLPattern({ pathname: userPath });
        http.createServer((req, res) => {
          if (userPattern.test(req.url)) res.end('user');
        });
        JS

      endpoints = Noir::JSHttpRouteExtractor.extract("server.js", code)
      endpoints.map { |endpoint| {endpoint.method, endpoint.url} }.should eq([{"GET", "/api/users/:id"}])
      endpoints.first.params.map(&.name).should eq(["id"])
    end

    it "finds URLPattern paths after other options" do
      code = <<-JS
        const http = require('http');
        const userPattern = new URLPattern({ baseURL: 'https://example.com', pathname: '/api/users/:id' });
        http.createServer((req, res) => {
          if (userPattern.test(req.url)) res.end('user');
        });
        JS

      endpoints = Noir::JSHttpRouteExtractor.extract("server.js", code)
      endpoints.map { |endpoint| {endpoint.method, endpoint.url} }.should eq([{"GET", "/api/users/:id"}])
      endpoints.first.params.map(&.name).should eq(["id"])
    end

    it "resolves URLPattern paths through object string constants" do
      code = <<-JS
        const ROUTES = { user: '/api/users/:id' };
        const userPattern = new URLPattern({ pathname: ROUTES.user });
        const http = require('http');
        http.createServer((req, res) => {
          if (userPattern.test(req.url)) res.end('user');
        });
        JS

      endpoints = Noir::JSHttpRouteExtractor.extract("server.js", code)
      endpoints.map { |endpoint| {endpoint.method, endpoint.url} }.should eq([{"GET", "/api/users/:id"}])
      endpoints.first.params.map(&.name).should eq(["id"])
    end

    it "resolves URLPattern template paths through local constants" do
      code = <<-JS
        const API_ROOT = '/api';
        const userPattern = new URLPattern({ pathname: `${API_ROOT}/users/:id` });
        const http = require('http');
        http.createServer((req, res) => {
          if (userPattern.test(req.url)) res.end('user');
        });
        JS

      endpoints = Noir::JSHttpRouteExtractor.extract("server.js", code)
      endpoints.map { |endpoint| {endpoint.method, endpoint.url} }.should eq([{"GET", "/api/users/:id"}])
      endpoints.first.params.map(&.name).should eq(["id"])
    end

    it "resolves URLPattern paths through imported string constants" do
      dir = File.tempname("noir-urlpattern-import")
      Dir.mkdir_p(dir)
      begin
        File.write(File.join(dir, "paths.js"), "export const USER_PATH = '/api/users/:id';\n")
        path = File.join(dir, "server.js")
        File.write(path, <<-JS)
          import { USER_PATH } from './paths.js';
          const http = require('http');
          const userPattern = new URLPattern({ pathname: USER_PATH });
          http.createServer((req, res) => {
            if (userPattern.test(req.url)) res.end('user');
          });
          JS

        endpoints = Noir::JSHttpRouteExtractor.extract(path, File.read(path))
        endpoints.map { |endpoint| {endpoint.method, endpoint.url} }.should eq([{"GET", "/api/users/:id"}])
        endpoints.first.params.map(&.name).should eq(["id"])
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "follows a core HTTP module loaded with await import" do
      code = <<-JS
        const http = await import('node:http');
        const other = await import('some-server');
        other.createServer((req, res) => {
          if (req.method === 'GET' && req.url === '/not-http') res.end('x');
        });
        http.createServer((req, res) => {
          if (req.method === 'GET' && req.url === '/status') res.end('ok');
        });
        JS

      endpoints = Noir::JSHttpRouteExtractor.extract("server.mjs", code)
      endpoints.map { |e| {e.method, e.url} }.should eq([{"GET", "/status"}])
    end

    it "follows a destructured createServer alias from await import" do
      code = <<-JS
        const { createServer: serve } = await import('node:https');
        serve((req, res) => {
          if (req.method === 'POST' && req.url === '/submit') res.end('ok');
        });
        JS

      endpoints = Noir::JSHttpRouteExtractor.extract("server.mts", code)
      endpoints.map { |e| {e.method, e.url} }.should eq([{"POST", "/submit"}])
    end
  end

  describe ".extract_runtime_serve" do
    it "does not let a Bun test comment hide production routes" do
      code = <<-TS
        // Tests in another file use bun:test.
        Bun.serve({
          fetch(req) {
            const url = new URL(req.url);
            if (url.pathname === "/live") return new Response("ok");
          },
        });
        TS

      endpoints = Noir::JSHttpRouteExtractor.extract_runtime_serve("main.ts", code, "Bun")
      endpoints.map { |endpoint| {endpoint.method, endpoint.url} }.should eq([{"GET", "/live"}])
    end

    it "keeps production Deno routes around a test server" do
      code = <<-TS
        Deno.serve((req) => {
          const url = new URL(req.url);
          if (url.pathname === "/live") return new Response("ok");
        });
        Deno . test("mock", () => {
          Deno.serve((req) => {
            const url = new URL(req.url);
            if (url.pathname === "/mock") return new Response("ok");
          });
        });
        Deno.serve((req) => {
          const url = new URL(req.url);
          if (url.pathname === "/ready") return new Response("ok");
        });
        TS

      endpoints = Noir::JSHttpRouteExtractor.extract_runtime_serve("main.ts", code, "Deno")
      endpoints.map { |endpoint| {endpoint.method, endpoint.url} }.should eq([{"GET", "/live"}, {"GET", "/ready"}])
    end

    it "keeps a large inline Deno.serve handler" do
      # The inline handler used to be escaped into an object-literal lookup
      # regex, which PCRE2 refused to compile once the handler was big.
      branches = (0...400).map { |i| "  if (url.pathname === \"/r#{i}\") return new Response(\"x\");\n" }.join
      code = "Deno.serve(async (req) => {\n  const url = new URL(req.url);\n#{branches}  return new Response(\"\");\n});\n"

      endpoints = Noir::JSHttpRouteExtractor.extract_runtime_serve("main.ts", code, "Deno")
      endpoints.size.should eq(400)
      endpoints.last.url.should eq("/r399")
    end
  end
end
