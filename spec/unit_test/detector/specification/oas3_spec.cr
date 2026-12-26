require "../../../spec_helper"
require "../../../../src/detector/detectors/specification/*"
require "../../../../src/models/code_locator"

describe "Detect OAS 3.0 Docs" do
  options = create_test_options
  instance = Detector::Specification::Oas3.new options

  it "json format" do
    content = <<-JSON
      {
        "openapi": "3.0.0",
        "info": "test"
      }
      JSON

    instance.detect("docs.json", content).should be_true
  end
  it "allows a JSON version on the line after its key" do
    instance.detect("multiline.json", %({"openapi":\n"3.1.0"})).should be_true
  end

  it "json format with a number beyond Int64" do
    content = %({"openapi": "3.0.0", "info": {"x-max": 18446744073709551615}})
    instance.detect("big.json", content).should be_true
  end

  it "yaml format" do
    content = <<-YAML
      openapi: 3.0.0
      info:
        version: 1.0.0
      YAML

    instance.detect("docs.yml", content).should be_true
  end

  it "uses the JSON reader for JSON objects saved as YAML" do
    locator = CodeLocator.instance
    locator.clear Noir::LocatorKeys::OAS3_JSON
    instance.detect("pets.yaml", "{\n\t\"openapi\": \"3.0.1\"\n}").should be_true
    locator.all(Noir::LocatorKeys::OAS3_JSON).should eq(["pets.yaml"])
  end

  it "checks the root version of flow mappings even when a nested key starts at column zero" do
    instance.detect("flow.yml", %({openapi: 3.1.0, paths: {}})).should be_true
    instance.detect("nested.yaml", %({"wrapper": {\n"openapi": "3.0.1"}})).should be_false
    instance.detect("other.yml", %({openapi: 2.0.0, child: {openapi: 3.1.0}})).should be_false
  end

  it "code_locator" do
    content = <<-JSON
      {
        "openapi": "3.0.0",
        "info": "test"
      }
      JSON

    locator = CodeLocator.instance
    locator.clear Noir::LocatorKeys::OAS3_JSON
    instance.detect("docs.json", content)
    locator.all(Noir::LocatorKeys::OAS3_JSON).should eq(["docs.json"])
  end
end
