require "../../spec_helper"
require "../../../src/output_builder/csv"
require "../../../src/output_builder/tsv"

private def check_delimited(builder, separator : Char)
  builder.io = io = IO::Memory.new
  builder.print([] of Endpoint)
  columns = %w[record_type method url protocol params tags project technology source rule_id severity message]
  io.to_s.should eq(columns.join(separator) + "\n")

  io.clear
  details = Details.new(PathInfo.new("src/한글,app.cr", 10))
  details.add_path(PathInfo.new("src/other.cr"))
  details.technology = "crystal"
  details.origins = [Origin.new("crystal", "code", "b"), Origin.new("other", "code", "a")]
  endpoint = Endpoint.new("/café/\"quoted\",\tpart\nend", "GET", details)
  endpoint.push_param(Param.new("page", "hidden-value", "query"))
  endpoint.add_tag(Tag.new("one,two", "", "test"))
  rule = PassiveScan.new(YAML.parse(%(id: example\ninfo: {name: 'Review, please', severity: high})))
  finding = PassiveScanResult.new(rule, "test.cr", 7, "hidden-extract")
  builder.analyzer_failures = [AnalyzerFailure.new("example", "bad\r\ninput\e[2J")]
  builder.print([endpoint], [finding])

  output = io.to_s
  output.lines.size.should eq(4)
  output.should_not contain("hidden")
  rows = CSV.parse(output, separator: separator)
  rows[0].should eq(columns)
  rows[1].should eq(["endpoint", "GET", "/café/\"quoted\",\\x09part\\x0aend", "http",
                     "page (query)", "one,two", "a, b", "crystal", "src/한글,app.cr:10, src/other.cr", "", "", ""])
  rows[2].should eq(["passive_result", "", "", "", "", "", "", "", "test.cr:7", "example", "high", "Review, please"])
  rows[3].should eq(["error", "", "", "", "", "", "", "example", "", "", "", "bad\\x0d\\x0ainput\\x1b[2J"])
end

describe OutputBuilderCsv do
  it "writes a header and quotes commas and double quotes in all record types" do
    options = create_test_options
    options["include_path"] = YAML::Any.new(true)
    check_delimited(OutputBuilderCsv.new(options), ',')
  end
end

describe OutputBuilderTsv do
  it "keeps embedded tabs and newlines inside a single field" do
    options = create_test_options
    options["include_path"] = YAML::Any.new(true)
    check_delimited(OutputBuilderTsv.new(options), '\t')
  end
end

describe OutputBuilderDelimited do
  it "protects formula prefixes in each record type and keeps source paths opt-in" do
    {OutputBuilderCsv.new(create_test_options), OutputBuilderTsv.new(create_test_options)}.each do |builder|
      builder.io = io = IO::Memory.new
      endpoint = Endpoint.new(" =1+2", "+SUM(1,2)", Details.new(PathInfo.new("private.cr")))
      endpoint.protocol = "@value"
      endpoint.push_param(Param.new("-1", "", "query"))
      rule = PassiveScan.new(YAML.parse(%(id: '=1'\ninfo: {name: '＋2'})))
      builder.analyzer_failures = [AnalyzerFailure.new("@tech", "=1+1")]
      builder.print([endpoint], [PassiveScanResult.new(rule, "-file", 7, "sample")])
      rows = CSV.parse(io.to_s, separator: builder.is_a?(OutputBuilderCsv) ? ',' : '\t')
      rows[1][1..4].should eq(["'+SUM(1,2)", "' =1+2", "'@value", "'-1 (query)"])
      rows[1][8].should eq("")
      rows[2][8..].should eq(["'-file:7", "'=1", "", "'＋2"])
      rows[3][7].should eq("'@tech")
      rows[3][11].should eq("'=1+1")
    end
  end
end
