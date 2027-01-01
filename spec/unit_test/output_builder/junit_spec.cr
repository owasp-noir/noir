require "../../spec_helper"
require "../../../src/output_builder/junit"
require "xml"

describe OutputBuilderJunit do
  it "reports one passing scan even when there are no endpoints" do
    builder = OutputBuilderJunit.new(create_test_options)
    builder.io = io = IO::Memory.new
    builder.print([] of Endpoint)
    doc = XML.parse(io.to_s)
    doc.errors.should be_nil
    doc.xpath_string("string(/testsuites/@tests)").should eq("1")
    doc.xpath_string("string(//testcase/@name)").should eq("Scan completed")
    doc.xpath_string("string(//property[@name='endpoints']/@value)").should eq("0")
    doc.xpath_nodes("//failure | //error").should be_empty
  end

  it "streams separate failure and error cases with safe XML and matching totals" do
    builder = OutputBuilderJunit.new(create_test_options)
    builder.io = io = IO::Memory.new
    rule = PassiveScan.new(YAML.parse(%(id: 'a&b'\ninfo: {name: 'Review <"x">', severity: high})))
    finding = PassiveScanResult.new(rule, "한글&<.cr", 7, "hidden-extract")
    builder.analyzer_failures = [AnalyzerFailure.new("a\"b", "bad\n\e\uFFFE\uFFFF\xff")]
    builder.print([Endpoint.new("/hidden", "POST")], [finding, finding])
    io.to_s.should_not contain("hidden")

    doc = XML.parse(io.to_s)
    doc.errors.should be_nil
    doc.xpath_nodes("/testsuites | /testsuites/testsuite").each do |node|
      node["tests"].should eq("3")
      node["failures"].should eq("2")
      node["errors"].should eq("1")
    end
    doc.xpath_string("string(//property/@value)").should eq("1")
    cases = doc.xpath_nodes("//testcase")
    cases.map(&.["name"]).should eq(["a&b #1", "a&b #2", "a\"b #1"])
    doc.xpath_nodes("//failure").size.should eq(2)
    doc.xpath_string("string(//failure/@type)").should eq("high")
    doc.xpath_string("string(//failure/@message)").should eq(%(Review <"x">))
    doc.xpath_string("string(//failure)").should eq("한글&<.cr:7")
    doc.xpath_string("string(//error/@message)").should eq("bad\\x0a\\x1b���")
  end
end
