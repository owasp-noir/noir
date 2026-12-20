require "../../spec_helper"
require "../../../src/miniparsers/js_parser"

describe Noir::JSParser do
  it "keeps loop paths after a bare return and inside a typed callback" do
    code = <<-TS
      import express from 'express';
      const app = express();
      ['/asi'].forEach(p => {
        if (disabled) return
        app.get(p, handler);
      });
      ['/typed'].forEach(function(p): "try" {
        app.get(p, handler);
        return "try";
      });
      TS
    routes = Noir::JSParser.new(code, source_path: "app.ts").parse_routes
    routes.map(&.path).sort!.should eq(["/asi", "/typed"])
  end

  describe "empty route paths" do
    it "keeps '' on app/router receivers, including an inline Fastify plugin's instance" do
      code = <<-JS
        const fastify = require('fastify')();
        fastify.register(async function (f) {
          f.get('', async () => 'x');
        }, { prefix: '/items' });
        const r = express.Router();
        r.get('', (req, res) => {});
        app.get('', (req, res) => {});
        JS
      routes = Noir::JSParser.new(code).parse_routes
      routes.count { |route| route.raw_path.empty? && route.method == "GET" }.should eq(3)
    end

    it "drops '' on cache and HTTP-client receivers" do
      code = <<-JS
        const express = require('express');
        cache.get('', (err, v) => {});
        client.post('', body);
        api.post('', payload);
        JS
      Noir::JSParser.new(code).parse_routes.should be_empty
    end
  end

  it "parses optional-chain route registrations while rejecting an optional HTTP client call" do
    code = <<-JS
      const express = require('express');
      const app = express();
      app?.get('/health', handler);
      app.route('/books')?.get(handler);
      app?.route('/optional-books')?.get(handler);
      const axios = require('axios');
      axios?.get('/outbound', handler);
      JS

    routes = Noir::JSParser.new(code).parse_routes
    routes.map { |route| "#{route.method} #{route.raw_path}" }.sort!.should eq(["GET /books", "GET /health", "GET /optional-books"])
  end

  it "keeps a ternary decimal literal separate from optional chaining" do
    tokens = Noir::JSLexer.new("const ratio = value?.3:0").tokenize
    tokens.map(&.value).should contain("?")
    tokens.map(&.value).should contain(".3")
  end

  describe "TypeScript type arguments" do
    it "reads a route whose verb carries type arguments" do
      code = <<-TS
        import Fastify from 'fastify';
        const app = Fastify();
        app.post<{ Body: { a: string } }>('/generic', async (req) => req.body.a);
        app.put<{ Params: P; Body: B }>('/items/:id', async () => 1);
        app.get<{
          Querystring: { q?: string; cb: () => void }
        }>(
          '/multi',
          async () => 1
        );
        router.get<Promise<Array<T>>>('/nested', handler);
        TS
      routes = Noir::JSParser.new(code).parse_routes
      routes.map { |r| "#{r.method} #{r.raw_path}" }.sort!.should eq(["GET /multi", "GET /nested", "POST /generic", "PUT /items/:id"])
    end

    it "keeps a comparison around a route intact" do
      code = <<-JS
        const express = require('express');
        if (items.length < 2) { app.get('/inside', (req, res) => {}) }
        if (n > (m)) { app.post('/after', (req, res) => {}) }
        JS
      routes = Noir::JSParser.new(code).parse_routes
      routes.map(&.raw_path).sort!.should eq(["/after", "/inside"])
    end
  end

  describe "TypeScript type arguments next to comparisons" do
    it "keeps a route between two semicolon-less comparisons" do
      code = <<-JS
        const express = require('express')
        const tooFew = config.workers < 2
        app.get('/asi-swallowed', (req, res) => res.send('x'))
        const expired = Date.now() > (config.start + config.ttl)
        app.get('/asi-after', (req, res) => res.send('y'))
        JS
      routes = Noir::JSParser.new(code).parse_routes
      routes.map(&.raw_path).sort!.should eq(["/asi-after", "/asi-swallowed"])
    end

    it "keeps a keyword-named verb call between two comparisons" do
      code = <<-JS
        const express = require('express')
        cfg.n < 2
        router.delete('/asi-keyword-method', h)
        a > (b)
        cfg.n < 2
        this.app.delete('/asi-this-delete', h)
        x > (y)
        JS
      routes = Noir::JSParser.new(code).parse_routes
      routes.map(&.raw_path).sort!.should eq(["/asi-keyword-method", "/asi-this-delete"])
    end

    it "keeps a route inside a ternary between comparisons" do
      code = <<-JS
        const express = require('express');
        const x = opts.all < limit ? app.get('/ternary-route', h) : n > (m);
        const y = a.b < c && app.post('/and-route', h) || d > (e);
        JS
      routes = Noir::JSParser.new(code).parse_routes
      routes.map(&.raw_path).sort!.should eq(["/and-route", "/ternary-route"])
    end

    it "still reads the type shapes TypeScript route calls use" do
      code = <<-TS
        import Fastify from 'fastify';
        app.get<A<B>, C>('/nested-list', h);
        app.get<Record<string, Array<{ a: number }>>>('/record', h);
        app.get<() => void>('/fn', h);
        app.get<{ cb: (x) => (string) }>('/fn-member', h);
        app.get<T,>('/trailing', h);
        app.get<'literal'>('/string-arg', h);
        app.get<T extends U ? A : B>('/conditional', h);
        app.get<{
          a: string;
          b: number
        }>('/multi-line', h);
        TS
      routes = Noir::JSParser.new(code).parse_routes
      routes.map(&.raw_path).sort!.should eq(["/conditional", "/fn", "/fn-member", "/multi-line", "/nested-list", "/record", "/string-arg", "/trailing"])
    end
  end

  describe "detect_framework" do
    it "detects express framework" do
      parser = Noir::JSParser.new("const express = require('express');")
      parser.detect_framework.should eq(:express)
    end

    it "detects fastify framework" do
      parser = Noir::JSParser.new("const fastify = require('fastify')();")
      parser.detect_framework.should eq(:fastify)
    end

    it "detects restify framework" do
      parser = Noir::JSParser.new("const restify = require('restify');")
      parser.detect_framework.should eq(:restify)
    end

    it "returns unknown for unrecognized frameworks" do
      parser = Noir::JSParser.new("const app = {};")
      parser.detect_framework.should eq(:unknown)
    end
  end

  describe "parse_routes" do
    it "parses basic Express GET route" do
      code = <<-JS
        const express = require('express');
        const app = express();
        app.get('/users', (req, res) => {});
        JS
      parser = Noir::JSParser.new(code)
      routes = parser.parse_routes

      routes.any? { |r| r.method == "GET" && r.path == "/users" }.should be_true
    end

    it "parses basic Express POST route" do
      code = <<-JS
        const express = require('express');
        const app = express();
        app.post('/users', (req, res) => {});
        JS
      parser = Noir::JSParser.new(code)
      routes = parser.parse_routes

      routes.any? { |r| r.method == "POST" && r.path == "/users" }.should be_true
    end

    it "parses multiple HTTP methods" do
      code = <<-JS
        const express = require('express');
        const app = express();
        app.get('/items', handler);
        app.post('/items', handler);
        app.put('/items/:id', handler);
        app.delete('/items/:id', handler);
        app.query('/items/search', handler);
        JS
      parser = Noir::JSParser.new(code)
      routes = parser.parse_routes

      routes.any? { |r| r.method == "GET" && r.path == "/items" }.should be_true
      routes.any? { |r| r.method == "POST" && r.path == "/items" }.should be_true
      routes.any? { |r| r.method == "PUT" && r.path == "/items/:id" }.should be_true
      routes.any? { |r| r.method == "DELETE" && r.path == "/items/:id" }.should be_true
      routes.any? { |r| r.method == "QUERY" && r.path == "/items/search" }.should be_true
    end

    it "extracts path parameters" do
      code = <<-JS
        const express = require('express');
        const app = express();
        app.get('/users/:id/posts/:postId', handler);
        JS
      parser = Noir::JSParser.new(code)
      routes = parser.parse_routes

      found = routes.find { |r| r.path == "/users/:id/posts/:postId" }
      found.should_not be_nil
      route = found.as(Noir::JSRoutePattern)
      param_names = route.params.map(&.name)
      param_names.should contain("id")
      param_names.should contain("postId")
    end

    it "handles router with prefix mounting" do
      code = <<-JS
        const express = require('express');
        const app = express();
        const router = express.Router();
        router.get('/items', handler);
        app.use('/api', router);
        JS
      parser = Noir::JSParser.new(code)
      routes = parser.parse_routes

      routes.any? { |r| r.method == "GET" && r.path == "/api/items" }.should be_true
    end

    it "parses route chaining with app.route()" do
      code = <<-JS
        const express = require('express');
        const app = express();
        app.route('/books')
          .get(handler)
          .post(handler);
        JS
      parser = Noir::JSParser.new(code)
      routes = parser.parse_routes

      routes.any? { |r| r.method == "GET" && r.path == "/books" }.should be_true
      routes.any? { |r| r.method == "POST" && r.path == "/books" }.should be_true
    end

    it "parses Fastify routes" do
      code = <<-JS
        const fastify = require('fastify')();
        fastify.get('/health', async (req, reply) => {});
        fastify.post('/data', async (req, reply) => {});
        JS
      parser = Noir::JSParser.new(code)
      routes = parser.parse_routes

      routes.any? { |r| r.method == "GET" && r.path == "/health" }.should be_true
      routes.any? { |r| r.method == "POST" && r.path == "/data" }.should be_true
    end

    it "parses Restify routes" do
      code = <<-JS
        const restify = require('restify');
        const server = restify.createServer();
        server.get('/items', handler);
        server.post('/items', handler);
        JS
      parser = Noir::JSParser.new(code)
      routes = parser.parse_routes

      routes.any? { |r| r.method == "GET" && r.path == "/items" }.should be_true
      routes.any? { |r| r.method == "POST" && r.path == "/items" }.should be_true
    end

    it "resolves constants in route paths" do
      code = <<-JS
        const express = require('express');
        const app = express();
        const API_PREFIX = '/api/v1';
        app.get(API_PREFIX + '/users', handler);
        JS
      parser = Noir::JSParser.new(code)
      routes = parser.parse_routes

      routes.any? { |r| r.method == "GET" && r.path == "/api/v1/users" }.should be_true
    end

    it "handles template literal paths" do
      code = <<-JS
        const express = require('express');
        const app = express();
        const version = 'v2';
        app.get(`/api/${version}/items`, handler);
        JS
      parser = Noir::JSParser.new(code)
      routes = parser.parse_routes

      routes.any? { |r| r.method == "GET" && r.path == "/api/v2/items" }.should be_true
    end

    it "deduplicates routes" do
      code = <<-JS
        const express = require('express');
        const app = express();
        app.get('/users', handler);
        JS
      parser = Noir::JSParser.new(code)
      routes = parser.parse_routes

      get_user_routes = routes.select { |r| r.method == "GET" && r.path == "/users" }
      get_user_routes.size.should eq(1)
    end

    it "filters invalid paths" do
      code = <<-JS
        const express = require('express');
        const app = express();
        app.get('/valid/path', handler);
        JS
      parser = Noir::JSParser.new(code)
      routes = parser.parse_routes

      routes.each do |route|
        route.path.includes?("://").should be_false
      end
    end

    it "does not exceed max iterations" do
      code = <<-JS
        const express = require('express');
        const app = express();
        app.get('/test', handler);
        JS
      parser = Noir::JSParser.new(code)
      parser.parse_routes

      parser.hit_max_iterations?.should be_false
    end
  end

  describe "route builder chains" do
    it "stops the .route() chain at the end of a semicolon-free statement" do
      # StandardJS / Prettier `semi: false` style. The chain walk used to
      # stop only at a `;`, so with none in the file it kept collecting
      # verbs from the following statements and hung them on /profile.
      code = <<-JS
        const express = require('express')
        const app = express()

        app.route('/profile')
          .get((req, res) => res.json({}))

        app.post('/orders', (req, res) => res.json({}))
        app.delete('/carts', (req, res) => res.json({}))
        JS
      routes = Noir::JSParser.new(code).parse_routes

      pairs = routes.map { |r| "#{r.method} #{r.path}" }.uniq!.sort!
      pairs.should eq(["DELETE /carts", "GET /profile", "POST /orders"])
    end

    it "still collects every verb of a real chain" do
      code = <<-JS
        const express = require('express');
        const app = express();
        app.route('/profile')
          .get((req, res) => res.json({}))
          .put((req, res) => res.json({}))
          .delete((req, res) => res.json({}));
        JS
      routes = Noir::JSParser.new(code).parse_routes

      methods = routes.select { |r| r.path == "/profile" }.map(&.method).uniq!.sort!
      methods.should eq(["DELETE", "GET", "PUT"])
    end
  end

  describe "handler-argument gate" do
    it "drops HTTP client calls that pass only a URL" do
      # NodeBB's test suite: `request` is an HTTP client, and the leading
      # `${nconf.get('url')}` is the server origin, not a mount prefix.
      code = <<-JS
        const nconf = require('nconf');
        const request = require('../src/request');

        describe('controllers', () => {
          it('loads config', async () => {
            const { body } = await request.get(`${nconf.get('url')}/api/config`);
            assert(body);
          });
        });
        JS
      routes = Noir::JSParser.new(code).parse_routes

      routes.should be_empty
    end

    it "drops HTTP client calls whose only extra argument is an options bag" do
      code = <<-JS
        const request = require('../src/request');
        await request.del(`${nconf.get('url')}/api/user/revokeme/session`, { jar });
        JS
      routes = Noir::JSParser.new(code).parse_routes

      routes.should be_empty
    end

    it "drops the Express settings getter" do
      code = <<-JS
        const express = require('express');
        const app = express();
        const engine = app.get('view engine');
        JS
      routes = Noir::JSParser.new(code).parse_routes

      routes.should be_empty
    end

    it "drops Map and cache lookups that borrow the verb shape" do
      code = <<-JS
        const cardName = PUBLIC_CARD_ASSET_NAMES.get(`${type}/${file}`);
        await lock.delete(machineKey);
        await serveCache.del(`/post/${pid}`);
        JS
      routes = Noir::JSParser.new(code).parse_routes

      routes.should be_empty
    end

    it "keeps a route whose path is a template literal with a mount prefix" do
      # The counterpart of the first example, from the same repository:
      # `${relativePath}` here IS a real Express mount prefix. Only the
      # handler argument tells the two apart.
      code = <<-JS
        const express = require('express');
        const app = express();
        app.get(`${relativePath}/ping`, pingController.ping);
        JS
      routes = Noir::JSParser.new(code).parse_routes

      routes.map { |r| "#{r.method} #{r.path}" }.should contain("GET /${relativePath}/ping")
    end

    it "keeps a Fastify route whose handler lives in the options object" do
      code = <<-JS
        const fastify = require('fastify')();
        fastify.get('/shorthand', { schema, handler });
        fastify.post('/opts-then-handler', { schema }, async (req, reply) => {});
        JS
      routes = Noir::JSParser.new(code).parse_routes

      pairs = routes.map { |r| "#{r.method} #{r.path}" }
      pairs.should contain("GET /shorthand")
      pairs.should contain("POST /opts-then-handler")
    end

    it "keeps a Koa named route whose handler follows the path" do
      code = <<-JS
        const Router = require('@koa/router');
        const router = new Router();
        router.get('users.show', '/users/:id', ctx => { ctx.body = {}; });
        JS
      routes = Noir::JSParser.new(code).parse_routes

      routes.map { |r| "#{r.method} #{r.path}" }.should contain("GET /users/:id")
    end

    it "rejects relative module specifiers as route paths" do
      # webpack Module Federation: `container.get('./index')` (Superset).
      code = <<-JS
        const factory = await container.get('./index');
        $.post('../jserror', { errorInfo });
        JS
      routes = Noir::JSParser.new(code).parse_routes

      routes.should be_empty
    end
  end

  describe "restify second-pass routes" do
    it "keeps routes after an applyRoutes() call" do
      code = <<-JS
        const restify = require('restify');
        const srv = restify.createServer();
        userRouter.get('/u', (req, res, next) => next());
        userRouter.applyRoutes(srv, '/users');
        srv.post({ path: '/after' }, (req, res, next) => next());
        srv.opts('/o', (req, res, next) => next());
        JS
      routes = Noir::JSParser.new(code).parse_routes.map { |r| "#{r.method} #{r.path}" }
      routes.should contain("POST /after")
      routes.should contain("OPTIONS /o")
    end

    it "reads { path } specs and opts on servers only, not on client option bags" do
      code = <<-JS
        const restify = require('restify');
        const http = require('http');
        const api = restify.createServer();
        api.get({ path: '/spec', version: '1.0.0' }, (req, res, next) => next());
        api.opts('/cors', (req, res, next) => next());
        http.get({ host: 'upstream', path: '/remote' }, (res) => res.resume());
        http.get({ socketPath: '/var/run/docker.sock', path: '/containers/json' }, (res) => {});
        upstream.get({ path: '/upstream/users', headers: { a: 1 } }, function (err, req, res, obj) {});
        store.get({ path: '/files/a.txt' }, (err, data) => {});
        cfg.opts('/x', handler);
        JS
      routes = Noir::JSParser.new(code).parse_routes.map { |r| "#{r.method} #{r.path}" }.uniq!.sort!
      routes.should eq(["GET /spec", "OPTIONS /cors"])
    end

    it "keeps { path } specs with custom keys and nested option objects" do
      # Restify keeps arbitrary spec keys on req.route.spec: manta-muskie's
      # `authAction`, node-restify-validation's `validation`, swagger docs.
      code = <<-JS
        const restify = require('restify');
        const server = restify.createServer();
        server.get({ path: '/:account', name: 'GetRootDir', authAction: 'getdirectory' }, (req, res, next) => next());
        server.post({ path: '/users', validation: { resources: { name: { isRequired: true }, headers: {} } } }, (req, res, next) => next());
        server.put({ url: '/docs', swagger: { summary: 'x', host: 'ignored-nested' } }, (req, res, next) => next());
        server.get({ path: '/upstream', headers: { a: 1 } }, (req, res, next) => next());
        JS
      routes = Noir::JSParser.new(code).parse_routes.map { |r| "#{r.method} #{r.path}" }.uniq!.sort!
      routes.should eq(["GET /:account", "POST /users", "PUT /docs"])
    end

    it "reads { path } routes past the first 10k tokens" do
      n = 2000
      code = String.build do |io|
        io << "const restify = require('restify');\nconst srv = restify.createServer();\n"
        n.times { |i| io << "srv.post({ path: '/r#{i}' }, (req, res, next) => next());\n" }
      end
      parser = Noir::JSParser.new(code)
      parser.parse_routes.map(&.path).uniq!.size.should eq(n)
      parser.hit_max_iterations?.should be_false
    end
  end

  describe "nested router prefixes" do
    it "applies each ancestor's prefix once on a three-level chain" do
      code = <<-JS
        const r0 = new Router();
        const r1 = new Router();
        const r2 = new Router();
        const r3 = new Router();
        r0.use('/a', r1.routes());
        r1.use('/b', r2.routes());
        r2.use('/c', r3.routes());
        r3.get('/leaf', (ctx) => { ctx.body = 1; });
        JS
      routes = Noir::JSParser.new(code).parse_routes
      routes.map(&.path).uniq!.should eq(["/a/b/c/leaf"])
    end

    it "does not memoize a router resolved mid-cycle with its parent cut" do
      code = <<-JS
        const p = express.Router();
        const q = express.Router();
        app.use("/root", q);
        p.use('/p', q);
        q.use('/q', p);
        p.get('/pp', (req, res) => res.end());
        JS
      Noir::JSParser.new(code).parse_routes.map(&.path).should contain("/root/q/pp")
    end

    it "stays bounded on a densely cyclic mount graph" do
      names = (0...14).map { |i| "r#{i}" }
      lines = names.map { |n| "const #{n} = express.Router();" }
      lines << "app.use('/root', r0);"
      names.each { |a| names.each { |b| lines << "#{a}.use('/#{b}', #{b});" unless a == b } }
      lines << "r13.get('/leaf', (req, res) => res.end());"
      routes = [] of Noir::JSRoutePattern
      elapsed = Time.measure { routes = Noir::JSParser.new(lines.join("\n")).parse_routes }
      elapsed.should be < 5.seconds
      routes.should_not be_empty
    end

    it "resolves a deep diamond lattice in bounded time and caps the prefixes" do
      depth = 16
      lines = [] of String
      (0..depth).each { |lv| lines << "const r#{lv}a = new Router();" << "const r#{lv}b = new Router();" }
      depth.times do |lv|
        %w[a b].each do |src|
          %w[a b].each { |dst| lines << "r#{lv}#{src}.use('/l#{lv}#{dst}', r#{lv + 1}#{dst}.routes());" }
        end
      end
      lines << "r#{depth}a.get('/leaf', (ctx) => { ctx.body = 1; });"

      parser = Noir::JSParser.new(lines.join("\n"))
      routes = [] of Noir::JSRoutePattern
      elapsed = Time.measure { routes = parser.parse_routes }
      elapsed.should be < 5.seconds
      routes.map(&.path).uniq!.size.should eq(Noir::JSParser::MAX_MOUNT_PREFIXES)
      parser.mount_prefixes_capped?.should be_true
    end
  end

  describe "method chains" do
    line_of = ->(code : String, pos : Int32) { code[0, pos].count('\n') + 1 }

    it "applies the receiver's prefix to every link, once, on its own line" do
      code = <<-JS
        const router = new Router({ prefix: '/api' });
        router
          .get('/users', (ctx) => {})
          .post('/users', (ctx) => {})
          .del('/users/:id', (ctx) => {});
        JS
      routes = Noir::JSParser.new(code).parse_routes
      routes.map { |r| {r.method, r.path, line_of.call(code, r.start_pos)} }.should eq([
        {"GET", "/api/users", 2},
        {"POST", "/api/users", 4},
        {"DEL", "/api/users/:id", 5},
      ])
    end

    it "reads every link in an Express file" do
      code = <<-JS
        const express = require('express');
        const router = express.Router();
        router.get('/a', (req, res) => {}).post('/b', (req, res) => {}).delete('/c', h);
        JS
      Noir::JSParser.new(code).parse_routes.map { |r| {r.method, r.path} }.sort!.should eq([
        {"DELETE", "/c"}, {"GET", "/a"}, {"POST", "/b"},
      ])
    end

    it "mounts a chained .route() and keeps basePath on the assigned instance" do
      code = <<-JS
        const books = new Hono().get('/', (c) => c.json(1));
        const app = new Hono().basePath('/api').get('/health', (c) => c.text('ok')).route('/books', books);
        const root = new Hono();
        root.get('/ping', (c) => c.text('pong'));
        const v2 = root.basePath('/v2');
        v2.get('/users', (c) => c.json([]));
        JS
      Noir::JSParser.new(code).parse_routes.map { |r| {r.method, r.path} }.sort!.should eq([
        {"GET", "/api/books/"}, {"GET", "/api/health"}, {"GET", "/ping"}, {"GET", "/v2/users"},
      ])
    end

    it "gives a path-less link the path of the verb link before it" do
      code = <<-JS
        app.get('/endpoint', (c) => c.text('a')).post((c) => c.text('b')).delete(handler);
        request(app).get('/x', (err, res) => {}).post(done);
        JS
      Noir::JSParser.new(code).parse_routes.map { |r| {r.method, r.path} }.sort!.should eq([
        {"DELETE", "/endpoint"}, {"GET", "/endpoint"}, {"POST", "/endpoint"},
      ])
    end
  end

  describe "member paths" do
    it "reads object-constant members and string class fields" do
      constants = {"ROUTES.users" => "/users"}
      code = <<-JS
        app.get(ROUTES.users, (req, res) => {});
        app.get(ROUTES.unknown, (req, res) => {});
        class UserRoute {
          public path = '/accounts';
          constructor() {
            this.router.get(`${this.path}`, h);
            this.router.delete(this.path + '/:id', h);
          }
        }
        JS
      Noir::JSParser.new(code, constants: constants).parse_routes.map { |r| {r.method, r.path} }.sort!.should eq([
        {"DELETE", "/accounts/:id"}, {"GET", "/accounts"}, {"GET", "/users"},
      ])
    end
  end

  describe "use() with several routers" do
    it "mounts every known router of the call" do
      code = <<-JS
        const a = express.Router();
        const b = express.Router();
        a.get('/a', h);
        b.get('/b', h);
        app.use('/p', a, b);
        app.use('/q', [a, b]);
        JS
      Noir::JSParser.new(code).parse_routes.map(&.path).sort!.should eq(["/p/a", "/p/b", "/q/a", "/q/b"])
    end
  end

  describe "JSRoutePattern" do
    it "stores method and path" do
      pattern = Noir::JSRoutePattern.new("GET", "/users")
      pattern.method.should eq("GET")
      pattern.path.should eq("/users")
    end

    it "stores raw_path" do
      pattern = Noir::JSRoutePattern.new("GET", "/api/users", "/users")
      pattern.raw_path.should eq("/users")
    end

    it "stores params" do
      pattern = Noir::JSRoutePattern.new("GET", "/users/:id")
      pattern.push_param(Param.new("id", "", "path"))
      pattern.params.size.should eq(1)
      pattern.params[0].name.should eq("id")
    end
  end
end
