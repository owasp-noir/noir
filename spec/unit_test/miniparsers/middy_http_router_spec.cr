require "../../spec_helper"
require "../../../src/miniparsers/middy_http_router"

describe Noir::MiddyHttpRouter do
  it "reads only the bound default import and resolves named handlers at the registration" do
    source = <<-TS
      import {default as register} from '@middy/http-router'
      function run(input: Event) { return getData(input) }
      const route = {method: 'PATCH', path: `/café`, handler: run}
      const options = {routes: [route]}
      const dead = [{method: 'GET', path: '/dead', handler: run}]
      unrelated(dead)
      export const api = register(options)
      function mock(register) { return register(dead) }
      TS
    routes = Noir::MiddyHttpRouter.extract(source, "index.ts", callees: true)
    routes.size.should eq(1)
    route = routes.first
    {route.method, route.path, route.line}.should eq({"PATCH", "/café", 3})
    handler = route.handler.not_nil!
    handler.body_line.should eq(2)
    handler.callees.map(&.first).should contain("getData")
  end

  it "skips invalid, dynamic and incomplete routes, comments and strings" do
    source = <<-JS
      const factory = require('@middy/http-router').default
      // factory([{method:"POST", path:"/comment", handler: fn}])
      const example = 'factory([{method:"GET", path:"/string", handler:fn}])'
      factory([
        {method: 'CONNECT', path: '/', handler: fn},
        {method: 'POST', path: `/${segment}`, handler: fn},
        {method: 'GET', path: '/missing'},
        {method: 'GET', path: '/overridden', handler: fn, ...options},
        {method: 'HEAD', path: '/ok', handler: fn}
      ])
      JS
    Noir::MiddyHttpRouter.extract(source, "index.cjs").map(&.path).should eq(["/ok"])
  end

  it "terminates on cyclic spreads and bindings" do
    source = <<-JS
      import routes from '@middy/http-router'
      const a = b, b = a
      const table = [...table, a, {method: 'OPTIONS', path: '/', handler: fn}]
      routes(table)
      JS
    Noir::MiddyHttpRouter.extract(source, "router.js").map(&.method).should eq(["OPTIONS"])
  end

  it "applies computed keys in order without trusting fields overwritten by unknown keys" do
    source = <<-JS
      import router from '@middy/http-router'
      const key = 'path'
      router([
        {method: 'GET', path: '/old', handler: fn, [key]: '/new'},
        {method: 'GET', path: '/unknown', handler: fn, [other]: value},
        {[other]: value, method: 'POST', path: '/safe', handler: fn}
      ])
      JS
    Noir::MiddyHttpRouter.extract(source, "index.js").map(&.path).should eq ["/new", "/safe"]
  end
end
