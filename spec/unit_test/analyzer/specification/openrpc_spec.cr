require "file_utils"
require "../../../spec_helper"
require "../../../../src/models/code_locator"
require "../../../../src/analyzer/analyzers/specification/openrpc"

describe "OpenRPC Analyzer" do
  it "resolves a method, parameter, and result from separate files" do
    dir = File.tempname("openrpc-refs")
    Dir.mkdir_p(File.join(dir, "methods"))
    Dir.mkdir_p(File.join(dir, "descriptors"))
    entry = File.join(dir, "openrpc.json")
    File.write(entry, %({"openrpc":"1.2.6","servers":[{"url":"/rpc"}],"methods":[{"$ref":"./methods/list.json"}]}))
    File.write(File.join(dir, "methods/list.json"), %({"name":"list","paramStructure":"by-name","params":[{"$ref":"../descriptors/page.json"}],"result":{"$ref":"../descriptors/result.json"}}))
    File.write(File.join(dir, "descriptors/page.json"), %({"name":"page","schema":{"type":"integer"}}))
    File.write(File.join(dir, "descriptors/result.json"), %({"name":"items","schema":{"type":"array"}}))
    locator = CodeLocator.instance
    locator.clear_all
    locator.push Noir::LocatorKeys::OPENRPC_JSON, entry
    options = create_test_options
    options["base"] = YAML::Any.new([YAML::Any.new(dir)])

    endpoints = Analyzer::Specification::OpenRpc.new(options).analyze
    endpoints.size.should eq(1)
    endpoint = endpoints.first
    {endpoint.url, endpoint.method}.should eq({"/rpc#list", "POST"})
    endpoint.params.map(&.name).should eq(["page", "jsonrpc_list"])
    JSON.parse(endpoint.params.last.value)["params"]["page"].as_s.should eq("")
    endpoint.tags.find! { |tag| tag.name == "jsonrpc-return" }.description.should eq("items")
  ensure
    CodeLocator.instance.clear_all
    FileUtils.rm_rf(dir) if dir
  end
end
