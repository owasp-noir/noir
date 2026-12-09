require "file_utils"
require "../../../../spec_helper"
require "../../../../../src/models/code_locator"
require "../../../../../src/analyzer/analyzers/javascript/fastify"

private def fastify_contract_routes(files : Hash(String, String)) : Array(Tuple(String, String, Int32?))
  dir = File.tempname("fastify_contract_spec")
  locator = CodeLocator.instance
  locator.clear_all
  begin
    Dir.mkdir_p(dir)
    files.each do |name, content|
      path = File.join(dir, name)
      File.write(path, content)
      locator.register_file(path, content)
    end
    options = create_test_options
    options["base"] = YAML::Any.new([YAML::Any.new(dir)])
    Analyzer::Javascript::Fastify.new(options).analyze.map do |endpoint|
      location = endpoint.details.code_paths.first
      {"#{endpoint.method} #{endpoint.url}", File.basename(location.path), location.line}
    end.sort_by!(&.[0])
  ensure
    locator.clear_all
    FileUtils.rm_rf(dir)
  end
end

describe "Fastify contract table routes" do
  it "reports only statically selected rows for a local helper" do
    routes = fastify_contract_routes({"app.ts" => <<-TS})
      import Fastify from 'fastify';
      const app = Fastify();
      app.get('/health', async () => ({}));
      const endpoints = {
        list: { method: 'GET', path: '/items' },
        unused: { method: 'POST', path: '/unused' },
      } as const;
      function route(handler, key: keyof typeof endpoints) {
        const entry = endpoints[key];
        app.route({ method: entry.method, url: entry.path, handler });
      }
      route(async () => ({}), 'list');
      route(async () => ({}), 'unknown');
      function unrelated({ route }) {
        route(async () => ({}), 'unused');
      }
      TS
    routes.should eq([{"GET /health", "app.ts", 3}, {"GET /items", "app.ts", 12}])
  end

  it "resolves an imported table and factory and attributes the route to its prefixed call" do
    app = <<-TS
      import Fastify from 'fastify';
      import { makeRouter as router } from './router'; // use the current factory
      const app = Fastify();
      app.register(async (plugin) => {
        const route = router(plugin);
        route('account.releaseDevice', async () => ({}));
      }, { prefix: '/v1' });
      TS
    router = <<-TS
      import type { FastifyInstance } from 'fastify';
      import { endpoints as contracts } from './contracts';
      // import { endpoints as contracts } from './old-contracts';
      export function makeRouter(app: FastifyInstance) {
        const typed = app.withTypeProvider();
        return function route(key: keyof typeof contracts, handler) {
          const entry = contracts[key];
          typed.route({ method: entry.method, url: entry.url, handler: async (req, reply) => handler(req, reply) });
        };
      }
      TS
    contracts = <<-TS
      export const endpoints = {
        'account.releaseDevice': { method: 'DELETE', url: '/devices/:uid' },
        unused: { method: 'GET', url: '/unused' },
      } as const;
      TS
    fastify_contract_routes({"app.ts" => app, "router.ts" => router, "contracts.ts" => contracts})
      .should eq([{"DELETE /v1/devices/:uid", "app.ts", 6}])
  end

  it "attributes dynamic calls to the table rows and retains explicit calls in other plugin scopes" do
    app = <<-TS
      import Fastify from 'fastify';
      import table from './contracts';
      const app = Fastify();
      const router = (server) => (key: keyof typeof table) => {
        const entry = table[key];
        server.route({ method: entry.method, url: entry.path, handler: async () => ({}) });
      };
      app.register(async (plugin) => {
        const register = router(plugin);
        register('list');
      }, { prefix: '/known' });
      app.register(async (plugin) => {
        const register = router(plugin);
        register(process.env.KEY);
      }, { prefix: '/dynamic' });
      TS
    contracts = <<-TS
      export default {
        list: { method: 'GET', path: '/list' },
        create: { method: 'POST', path: '/create' },
        invalid: { method: 'CUSTOM', path: '/invalid' },
        incomplete: { path: '/incomplete' },
      } as const;
      TS
    fastify_contract_routes({"app.ts" => app, "contracts.ts" => contracts}).should eq([
      {"GET /dynamic/list", "contracts.ts", 2},
      {"GET /known/list", "app.ts", 10},
      {"POST /dynamic/create", "contracts.ts", 3},
    ])
  end

  it "mounts on the factory receiver and prefers an explicit call to a dynamic one" do
    app = <<-TS
      import Fastify from 'fastify';
      import bindRoutes from './router';
      // import bindRoutes from './old-router';
      const app = Fastify();
      const route = bindRoutes(app);
      app.register(async (plugin) => {
        route(process.env.KEY);
        route('list');
        route(process.env.OTHER_KEY);
      }, { prefix: '/other' });
      TS
    router = <<-TS
      export default (app) => {
        const table = {
          list: { method: 'GET', path: '/list' },
          create: { method: 'POST', path: '/create' },
        } as const;
        return (key: keyof typeof table) => {
          const entry = table[key];
          app.route({ method: entry.method, url: entry.path, handler: async () => ({}) });
        };
      };
      TS
    fastify_contract_routes({"app.ts" => app, "router.ts" => router}).should eq([
      {"GET /list", "app.ts", 8},
      {"POST /create", "router.ts", 4},
    ])
  end
end
