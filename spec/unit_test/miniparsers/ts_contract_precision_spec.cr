require "spec"
require "../../../src/miniparsers/ts_contract_extractor"

describe "TypeScript contract input precision" do
  it "does not reuse stale mutable schema bindings" do
    source = "let Input = z.object({ stale: s }); Input = runtime(); const api = c.router({ read: { method: 'GET', path: '/items', query: Input } });"
    Noir::TSContractExtractor.ts_rest(source, "api.ts").first.params.should be_empty
    source = "const Input = z.object({ live: s }); const api = c.router({ read: { method: 'GET', path: '/items', query: Input } });"
    Noir::TSContractExtractor.ts_rest(source, "api.ts").first.params.should eq([{"live", "query"}])
  end

  it "keeps optional, constrained, composite, and catch-all slots out of query fields" do
    route = Noir::TSContractExtractor::Route.new("GET", "/files/:id(\\d+)?/{+rest}/:name.:ext/*tail", 1)
    route.add_fields(%w[id rest name ext tail q], "query")
    route.add_fields(["id"], "header")
    route.params.should eq([{"q", "query"}, {"id", "header"}])
  end
end
