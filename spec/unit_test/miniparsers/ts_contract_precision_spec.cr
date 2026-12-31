require "spec"
require "../../../src/miniparsers/ts_contract_extractor"

describe "TypeScript contract input precision" do
  it "does not reuse stale mutable schema bindings" do
    source = "let Input = z.object({ stale: s }); Input = runtime(); const api = c.router({ read: { method: 'GET', path: '/items', query: Input } });"
    Noir::TSContractExtractor.ts_rest(source, "api.ts").first.params.should be_empty
    source = "const Input = z.object({ live: s }); const api = c.router({ read: { method: 'GET', path: '/items', query: Input } });"
    Noir::TSContractExtractor.ts_rest(source, "api.ts").first.params.should eq([{"live", "query"}])
  end
end
