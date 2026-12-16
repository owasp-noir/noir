require "../../../spec_helper"
require "../../../../src/models/code_locator"
require "../../../../src/analyzer/analyzers/specification/odata"

describe "OData Analyzer" do
  it "keeps entity keys on create but excludes them from update bodies" do
    fixture = File.expand_path("spec/functional_test/fixtures/specification/odata/metadata.xml")
    path = File.tempname("odata-keys", ".xml")
    File.write(path, File.read(fixture))
    locator = CodeLocator.instance
    locator.clear_all
    locator.push Noir::LocatorKeys::ODATA_SPEC, path

    endpoints = Analyzer::Specification::OData.new(create_test_options).analyze
    endpoints.size.should eq(9)
    create = endpoints.find! { |e| e.url == "/Products" && e.method == "POST" }
    update = endpoints.find! { |e| e.url == "/Products({key})" && e.method == "PATCH" }
    singleton_update = endpoints.find! { |e| e.url == "/Me" && e.method == "PATCH" }

    create.params.map(&.name).should eq(["ID", "Name", "Price"])
    update.params.map(&.name).should eq(["key", "Name", "Price"])
    singleton_update.params.map(&.name).should eq(["Email"])
  ensure
    CodeLocator.instance.clear_all
    File.delete(path) if path && File.exists?(path)
  end
end
