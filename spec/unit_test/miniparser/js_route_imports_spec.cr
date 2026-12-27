require "spec"
require "../../../src/miniparsers/js_route_imports"

private def router_bindings(source)
  result = [] of String
  Noir::JSRouteImports.each(source) do |local, file, exported|
    result << "#{local}:#{file}:#{exported}"
  end
  result
end

describe Noir::JSRouteImports do
  it "preserves both bindings in mixed clauses" do
    router_bindings(<<-JS).should eq(["primary:./list:", "admin:./list:router", "report:./list:report", "base:./service:", "api:./service:"])
      import primary, { router as admin, report } from './list';
      import base, * as api from './service';
      JS
  end

  it "maps a renamed default to the module key" do
    router_bindings(<<-JS).should eq(["$router:./routes.js:", "$users:./routes.js:users"])
      import { default as $router, users as $users } from './routes.js';
      JS
  end

  it "handles compact imports without accepting type-only entries" do
    router_bindings(<<-JS).should eq(["list:./routes:users", "pages:./pages:"])
      import{type User, users as list}from'./routes';
      import type { OnlyTypes } from './types';
      import*as pages from './pages';
      JS
  end

  it "ignores examples inside strings and templates" do
    router_bindings(<<-JS).should eq(["ok:./real:ok"])
      const pattern = "import nope from './fake'";
      const text = `import { bad } from './fake'`;
      import { ok } from './real';
      JS
  end

  it "distinguishes a CommonJS property from the entire module" do
    router_bindings(<<-JS).should eq(["$user:./api:users", "saved:./api:", "api:./index:"])
      const $user = require('./api').users;
      const saved = require('./api').default;
      const sample = "const router = require('./fake')";
      let api = require('./index');
      JS
  end

  it "recognizes static CommonJS property brackets" do
    router_bindings(<<-JS).should eq(["named:./catalog:items", "router:./admin:"])
      const named = require('./catalog')['items'];
      const router = require('./admin')["default"];
      JS
  end

  it "rejects unresolved member chains instead of mounting the whole file" do
    router_bindings(<<-JS).should eq(["api:./index:"])
      const dynamic = require('./data')[name];
      const nested = require('./catalog').group.child;
      const api = require('./index');
      JS
  end

  it "accepts an existing byte mask after multibyte text" do
    source = "const note = `한글 import x from './x'`; import y from './y';"
    mask = Noir::JSLiteralScanner.blank_literals(source)
    locals = [] of String
    Noir::JSRouteImports.each(source, mask) { |local, _, _| locals << local }
    locals.should eq(["y"])
  end
end
