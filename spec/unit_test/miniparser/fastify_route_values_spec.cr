require "spec"
require "../../../src/miniparsers/fastify_contract_extractor"

private def fastify_value(source : String) : String?
  result = nil.as(String?)
  Noir::TreeSitter.parse_js_family(source, "routes.ts") do |root|
    syntax = Noir::FastifyContractExtractor::Syntax.new(source)
    Noir::TreeSitter.walk(root) do |node|
      next unless Noir::TreeSitter.node_type(node) == "call_expression"
      args = Noir::TreeSitter.field(node, "arguments") || next
      value = Noir::TreeSitter.first_named_arg(args) || next
      if Noir::TreeSitter.node_type(value) == "object"
        value = Noir::TreeSitter.first_named_arg(value) || next
      end
      result = syntax.route_string(value)
    end
  end
  result
end

private def fastify_methods(source : String)
  result = [] of String
  Noir::TreeSitter.parse_js_family(source, "routes.ts") do |root|
    syntax = Noir::FastifyContractExtractor::Syntax.new(source)
    Noir::TreeSitter.walk(root) do |node|
      next unless Noir::TreeSitter.node_type(node) == "array"
      syntax.each_method(node, true) { |name| result << name }
    end
  end
  result
end

describe "Fastify route values" do
  it "folds only complete static string sums" do
    fastify_value(<<-TS).should eq("/api/v1/items")
      route('/api' + ('/v1' + '/items'));
      TS
  end

  it "rejects dynamic suffixes without minting a prefix route" do
    fastify_value(<<-TS).should be_nil
      route('/api/' + process.env.ITEM);
      TS
  end

  it "does not fold other binary operators" do
    fastify_value(<<-TS).should be_nil
      route('/a' || '/b');
      TS
  end

  it "resolves scoped constant path fragments" do
    fastify_value(<<-TS).should eq("/v1/list")
      const base = '/v1'; route(base + '/list');
      TS
  end

  it "does not borrow an outer value across a parameter" do
    fastify_value(<<-TS).should be_nil
      const url = '/top'; function mount(url: string) { route(url); }
      TS
  end

  it "rejects mutable path bindings" do
    fastify_value(<<-TS).should be_nil
      let url = '/stale'; url = computed; route(url);
      TS
  end

  it "resolves URL shorthand through local aliases" do
    fastify_value(<<-TS).should eq("/users")
      const path = '/users'; const url = (path as const); route({url});
      TS
  end

  it "rejects an alias cycle" do
    fastify_value(<<-TS).should be_nil
      const url = path; const path = url; route({url});
      TS
  end

  it "folds a template with two static substitutions" do
    fastify_value(<<-TS).should eq("/api/v1/health")
      const root = '/api'; const version = 'v1'; route(`${root}/${version}/health`);
      TS
  end

  it "rejects templates with an unknown substitution" do
    fastify_value(<<-TS).should be_nil
      const base = '/api'; route(`${base}/${unknown}`);
      TS
  end

  it "limits expansion of repeatedly doubled constants" do
    fastify_value(<<-TS).should be_nil
      const a = '/a'; const b = a + a; const c = b + b; const d = c + c;
      const e = d + d; const f = e + e; const g = f + f; route(g);
      TS
  end

  it "uses the nearest constant inside an exported plugin" do
    fastify_value(<<-TS).should eq("/inner")
      const path = '/outer'; export function mount() { const path = '/inner'; route(path); }
      TS
  end

  it "reads method shorthand and assertions" do
    fastify_value(<<-TS).should eq("POST")
      const method = ('POST' as const); route({method});
      TS
  end

  it "reads individual constants from mixed method arrays" do
    fastify_methods(<<-TS).should eq(["get", "patch", "put"])
      const patch = 'PATCH'; const methods = ['GET', patch, other, 'PUT' as const];
      TS
  end

  it "retains config readers and ignores ordinary helper files" do
    {"route(opts)", "register<Plugin>(fn)", "query?.('/all', fn)", "(app.route)(opts)", "app.route!(opts)", "(app.route as Fn)(opts)"}.each do |source|
      Noir::FastifyContractExtractor.auxiliary_call?(source).should be_true
    end
    Noir::FastifyContractExtractor.auxiliary_call?("export const format = (x) => x.trim();").should be_false
  end

  it "respects parameters that shadow constants in class methods" do
    fastify_value(<<-TS).should be_nil
      const url = '/outer'; class Routes { mount(url: string) { route(url); } }
      TS
  end
end
