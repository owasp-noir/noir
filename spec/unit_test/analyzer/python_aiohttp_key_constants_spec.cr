require "../../spec_helper"
require "../../../src/analyzer/analyzers/python/aiohttp"

class AiohttpComputedKeyHarness < Analyzer::Python::Aiohttp
  def request_fields(source : String, body : String, path = "app.py", reader = "request")
    extract_request_params(body, "GET", reader, constants: request_key_lookup(path, source)).map { |param| {param.name, param.param_type} }
  end
end

describe "aiohttp computed request keys" do
  it "resolves a named separator from the handler module" do
    analyzer = AiohttpComputedKeyHarness.new(create_test_options)
    analyzer.request_fields("SEP = '_'; NAME = 'page'", "return request.query[SEP.join([NAME, 'size'])]")
      .should eq([{"page_size", "query"}])
  end

  it "respects local and parameter shadowing of module names" do
    analyzer = AiohttpComputedKeyHarness.new(create_test_options)
    analyzer.request_fields("NAME = 'outer'", "NAME = 'inner'; return request.query[NAME]")
      .should eq([{"inner", "query"}])
    analyzer.request_fields("NAME = 'outer'", "def handler(request, NAME): return request.query[NAME]").should be_empty
    analyzer.request_fields("NAME = 'outer'", "def handler(request):\n    request.query[NAME]\n    NAME = dynamic").should be_empty
  end

  it "does not retain a value across an uncertain module write" do
    analyzer = AiohttpComputedKeyHarness.new(create_test_options)
    analyzer.request_fields("NAME = 'old'; NAME = dynamic", "return request.query[NAME]").should be_empty
    analyzer.request_fields("NAME = 'old'\nif enabled: NAME = 'other'", "return request.query[NAME]", "conditional.py").should be_empty
  end

  it "keeps exports of different defining modules separate" do
    analyzer = AiohttpComputedKeyHarness.new(create_test_options)
    analyzer.request_fields("NAME = 'first'", "return request.query[NAME]", "first.py").should eq([{"first", "query"}])
    analyzer.request_fields("NAME = 'second'", "return request.query[NAME]", "second.py").should eq([{"second", "query"}])
  end

  it "uses final module initialization for alternate request receivers" do
    analyzer = AiohttpComputedKeyHarness.new(create_test_options)
    analyzer.request_fields("NAME = 'old'; NAME = 'X-Key'", "return self.request.headers[NAME]", reader: "self.request")
      .should eq([{"X-Key", "header"}])
  end
end
