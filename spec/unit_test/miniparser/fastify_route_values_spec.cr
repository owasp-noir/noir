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
      result = syntax.route_string(value)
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
    fastify_value(<<-TS).should eq(nil)
      route('/api/' + process.env.ITEM);
      TS
  end

  it "does not fold other binary operators" do
    fastify_value(<<-TS).should eq(nil)
      route('/a' || '/b');
      TS
  end
end
