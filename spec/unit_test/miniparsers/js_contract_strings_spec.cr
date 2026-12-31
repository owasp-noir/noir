require "spec"
require "../../../src/miniparsers/fastify_contract_extractor"

private def contract_js_string(source : String)
  value = nil.as(String?)
  Noir::TreeSitter.parse_js_family(source, "contracts.ts") do |root|
    syntax = Noir::FastifyContractExtractor::Syntax.new(source)
    Noir::TreeSitter.walk(root) do |node|
      next unless Noir::TreeSitter.node_type(node) == "variable_declarator"
      name = Noir::TreeSitter.field(node, "name") || next
      next unless Noir::TreeSitter.node_text(name, source) == "result"
      Noir::TreeSitter.field(node, "value").try { |expr| value = syntax.route_string(expr) }
    end
  end
  value
end

describe "JavaScript contract strings" do
  it "decodes escaped paths and escaped template interpolation" do
    contract_js_string(%q(const result = '/\x61pi/\uD83D\uDE80';)).should eq("/api/🚀")
    contract_js_string(%q(const result = `/\u0061/\${fixed}`;)).should eq("/a/${fixed}")
    contract_js_string(%q(const result = `/dynamic/${unknown}`;)).should be_nil
  end
end
