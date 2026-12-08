require "../../../spec_helper"
require "../../../../src/detector/detectors/specification/*"

private ODATA_V4_METADATA = <<-XML
  <?xml version="1.0" encoding="utf-8"?>
  <edmx:Edmx Version="4.0" xmlns:edmx="http://docs.oasis-open.org/odata/ns/edmx">
    <edmx:DataServices>
      <Schema Namespace="Demo" xmlns="http://docs.oasis-open.org/odata/ns/edm"/>
    </edmx:DataServices>
  </edmx:Edmx>
  XML

private ODATA_V2_METADATA = <<-XML
  <?xml version="1.0" encoding="utf-8"?>
  <edmx:Edmx Version="1.0" xmlns:edmx="http://schemas.microsoft.com/ado/2007/06/edmx">
    <edmx:DataServices>
      <Schema Namespace="Legacy" xmlns="http://schemas.microsoft.com/ado/2008/09/edm"/>
    </edmx:DataServices>
  </edmx:Edmx>
  XML

describe "Detect OData" do
  options = create_test_options
  instance = Detector::Specification::OData.new options
  locator = CodeLocator.instance
  locator_key = Noir::LocatorKeys::ODATA_SPEC

  before_each { locator.clear(locator_key) }
  after_each { locator.clear(locator_key) }

  it "detects the docs.oasis-open.org/odata namespace" do
    instance.detect("metadata.xml", ODATA_V4_METADATA).should be_true
  end

  it "detects the $metadata basename" do
    instance.detect("$metadata", ODATA_V4_METADATA).should be_true
    instance.detect("service/$metadata", ODATA_V4_METADATA).should be_true
  end

  it "detects the schemas.microsoft.com/ado/ namespace" do
    instance.detect("svc.edmx", ODATA_V2_METADATA).should be_true
    instance.detect("model.csdl", ODATA_V2_METADATA).should be_true
  end

  it "rejects the root marker without a namespace" do
    instance.detect("metadata.xml", "<edmx:Edmx/>").should be_false
  end

  it "rejects a namespace without the root marker" do
    instance.detect("metadata.xml", %(<wsdl xmlns:x="http://docs.oasis-open.org/odata/ns/edm"/>)).should be_false
  end

  it "rejects Entity Framework .edmx models without DataServices" do
    ef_edmx = <<-XML
      <edmx:Edmx Version="3.0" xmlns:edmx="http://schemas.microsoft.com/ado/2009/11/edmx">
        <edmx:Runtime>
          <edmx:ConceptualModels/>
        </edmx:Runtime>
      </edmx:Edmx>
      XML
    instance.detect("Model.edmx", ef_edmx).should be_false
  end

  it "rejects a file with the wrong extension" do
    instance.detect("metadata.json", ODATA_V4_METADATA).should be_false
  end

  it "registers only matching files in the code locator" do
    instance.detect("metadata.xml", ODATA_V4_METADATA)
    instance.detect("svc.edmx", ODATA_V2_METADATA)
    instance.detect("metadata.json", ODATA_V4_METADATA)
    instance.detect("other.xml", "<edmx:Edmx/>")
    locator.all(locator_key).should eq(["metadata.xml", "svc.edmx"])
  end
end
