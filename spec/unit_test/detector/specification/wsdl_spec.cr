require "../../../spec_helper"
require "../../../../src/detector/detectors/specification/*"

describe "Detect WSDL" do
  options = create_test_options
  instance = Detector::Specification::WSDL.new options

  it "wsdl extension with wsdl:definitions" do
    sample = %(<?xml version="1.0"?><wsdl:definitions xmlns:wsdl="http://schemas.xmlsoap.org/wsdl/"></wsdl:definitions>)
    instance.detect("service.wsdl", sample).should be_true
  end

  it "supports custom XML prefixes and WSDL 2.0 description root" do
    custom = %(<?xml version="1.0"?><w:definitions xmlns:w="http://schemas.xmlsoap.org/wsdl/"></w:definitions>)
    instance.detect("custom.wsdl", custom).should be_true

    wsdl2 = %(<?xml version="1.0"?><description xmlns="http://www.w3.org/ns/wsdl"></description>)
    instance.detect("service2.wsdl", wsdl2).should be_true
  end

  it "rejects unrelated xml" do
    instance.detect("settings.xml", "<config><items/></config>").should be_false
  end

  it "code_locator" do
    locator = CodeLocator.instance
    locator.clear Noir::LocatorKeys::WSDL_SPEC
    sample = %(<?xml version="1.0"?><wsdl:definitions xmlns:wsdl="http://schemas.xmlsoap.org/wsdl/"></wsdl:definitions>)
    instance.detect("service.wsdl", sample)
    locator.all(Noir::LocatorKeys::WSDL_SPEC).should eq(["service.wsdl"])
  end
end
