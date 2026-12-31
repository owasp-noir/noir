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
  it "decodes template fragments around statically resolved contract substitutions" do
    contract_js_string(%q(const BASE = '/api'; const result = `${BASE}/\x69tems/\uD83D\uDE80`;)).should eq("/api/items/🚀")
    contract_js_string(%q(const BASE = '/a`b'; const result = `${BASE}/items`;)).should eq("/a`b/items")
    contract_js_string(%q(const BASE = runtime(); const result = `${BASE}/items`;)).should be_nil
  end
  it "decodes escaped paths and escaped template interpolation" do
    contract_js_string(%q(const result = '/\x61pi/\uD83D\uDE80';)).should eq("/api/🚀")
    contract_js_string(%q(const result = `/\u0061/\${fixed}`;)).should eq("/a/${fixed}")
    contract_js_string(%q(const result = `/dynamic/${unknown}`;)).should be_nil
  end
end
