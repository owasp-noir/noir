require "../../spec_helper"
require "../../../src/output_builder/markdown_summary"

describe OutputBuilderMarkdownSummary do
  it "keeps totals but omits empty breakdowns on a clean, empty scan" do
    builder = OutputBuilderMarkdownSummary.new(create_test_options)
    builder.io = io = IO::Memory.new
    builder.print([] of Endpoint)
    io.to_s.should contain("| 0 | 0 | 0 | 0 |")
    io.to_s.should_not contain("Count")
    io.to_s.should_not contain("Incomplete")
  end

  it "shows incomplete scans and counts in a stable order without rendering input labels" do
    builder = OutputBuilderMarkdownSummary.new(create_test_options)
    builder.io = io = IO::Memory.new
    builder.analyzer_failures = [AnalyzerFailure.new("hidden", "hidden")]
    endpoint = Endpoint.new("/hidden", "POST", [Param.new("a", "hidden", "query")])
    entries = [endpoint, Endpoint.new("/other", "GET"), endpoint]
    findings = ["low", "hidden|value", "high"].map do |level|
      rule = PassiveScan.new(YAML.parse(%(id: hidden\ninfo: {severity: '#{level}'})))
      PassiveScanResult.new(rule, "hidden", 7, "hidden")
    end
    builder.print(entries, findings)
    output = io.to_s
    output.should contain("Incomplete scan")
    output.should contain("| 3 | 2 | 3 | 1 |")
    output.should contain("| GET | 1 |\n| POST | 2 |")
    output.should contain("| high | 1 |\n| low | 1 |\n| Other | 1 |")
    output.should_not contain("hidden")
    io.clear
    builder.print(entries.reverse, findings.reverse)
    io.to_s.should eq(output)
  end

  it "keeps the report bounded with many distinct custom methods" do
    builder = OutputBuilderMarkdownSummary.new(create_test_options)
    builder.io = io = IO::Memory.new
    entries = Array.new(2_000) { |i| Endpoint.new("/", "custom|\n#{i}") }
    builder.print(entries)
    io.to_s.should contain("| Other | 2000 |")
    io.to_s.should_not contain("custom")
    io.size.should be < 512
  end
end
