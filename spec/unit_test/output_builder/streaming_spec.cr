require "../../spec_helper"
require "../../../src/output_builder/csv"
require "../../../src/output_builder/diff"
require "../../../src/output_builder/html"
require "../../../src/output_builder/json"
require "../../../src/output_builder/jsonl"
require "../../../src/output_builder/markdown_table"
require "../../../src/output_builder/postman"
require "../../../src/output_builder/sarif"
require "../../../src/output_builder/toml"
require "../../../src/output_builder/tsv"
require "../../../src/output_builder/yaml"
require "toml"

private class ReportSink < IO::Memory
  getter largest_write = 0
  getter writes = 0

  def initialize(@fail_on_second : Errno? = nil)
    super()
  end

  def write(slice : Bytes) : Nil
    @writes += 1
    if @writes == 2 && (error = @fail_on_second)
      raise IO::Error.from_os_error("write", error)
    end
    @largest_write = Math.max(@largest_write, slice.size)
    super
  end
end

private def check_report_writes(builder, entries)
  builder.io = sink = ReportSink.new
  builder.print(entries)
  sink.writes.should be < entries.size
  sink.largest_write.should be <= IO::DEFAULT_BUFFER_SIZE
  sink.to_s.should end_with("\n")
  sink.to_s.should_not end_with("\n\n")
  sink.to_s.should contain("/café/511")
end

private def with_report_template(template : String, &)
  home = File.tempname("noir-report-home")
  Dir.mkdir(home)
  previous = ENV["NOIR_HOME"]?
  begin
    ENV["NOIR_HOME"] = home
    File.write(File.join(home, "report-template.html"), template)
    yield home
  ensure
    previous ? (ENV["NOIR_HOME"] = previous) : ENV.delete("NOIR_HOME")
    FileUtils.rm_rf(home)
  end
end

describe "Streaming reports" do
  it "writes many small records in batches and preserves the final newline" do
    entries = Array.new(512) { |i| Endpoint.new("/café/#{i}", "GET") }
    options = create_test_options
    check_report_writes(OutputBuilderCsv.new(options), entries)
    check_report_writes(OutputBuilderTsv.new(options), entries)
    check_report_writes(OutputBuilderMarkdownTable.new(options), entries)
    check_report_writes(OutputBuilderJson.new(options), entries)
    check_report_writes(OutputBuilderJsonl.new(options), entries)
    check_report_writes(OutputBuilderYaml.new(options), entries)
    check_report_writes(OutputBuilderToml.new(options), entries)
    check_report_writes(OutputBuilderSarif.new(options), entries)
  end

  it "keeps JSONL record boundaries and order in the file after stdout breaks" do
    output = File.tempname("noir-jsonl")
    begin
      options = create_test_options
      options["output"] = YAML::Any.new(output)
      builder = OutputBuilderJsonl.new(options)
      builder.io = sink = ReportSink.new(Errno::EPIPE)
      builder.print([] of Endpoint)
      sink.writes.should eq(0)
      File.exists?(output).should be_false

      entries = Array.new(512) { |i| Endpoint.new("/한글/\n\e[2J/#{i}", "GET") }
      rule = PassiveScan.new(YAML.parse("id: example"))
      result = PassiveScanResult.new(rule, "test.cr", 7, "a\nb")
      failure = AnalyzerFailure.new("test", "message\nwith lines")
      builder.analyzer_failures = [failure]
      builder.print(entries, [result])
      sink.writes.should eq(2)
      saved = File.read(output)
      saved.should eq(entries.join("\n", &.to_json) + "\n#{result.to_json}\n#{failure.to_json}\n")
    ensure
      NoirOutputFiles.reset
      File.delete?(output)
    end
  end

  it "preserves YAML aliases and the final newline in reports and diffs" do
    entry = Endpoint.new("/café/\e[2J", "GET")
    entries = [entry, entry]
    builder = OutputBuilderYaml.new(create_test_options)
    builder.io = sink = IO::Memory.new
    builder.print(entries)
    sink.to_s.should eq({"endpoints" => entries, "passive_results" => [] of PassiveScanResult, "errors" => [] of AnalyzerFailure}.to_yaml)
    sink.to_s.should_not contain('\e')

    diff = OutputBuilderDiff.new(create_test_options)
    diff.io = sink = IO::Memory.new
    result = diff.diff(entries, [] of Endpoint)
    diff.print_yaml(result)
    sink.to_s.should eq(result.merge(errors: diff.analyzer_failures).to_yaml)
  end

  it "streams HTML cards in group order without buffering the section" do
    with_report_template("<%= noir_endpoints %>") do
      entries = Array.new(100) { |i| Endpoint.new(i.even? ? "/b/#{i}" : "/a/#{i}", "GET") }
      builder = OutputBuilderHtml.new(create_test_options)
      builder.io = sink = ReportSink.new
      builder.print(entries)

      sink.largest_write.should be < IO::DEFAULT_BUFFER_SIZE
      html = sink.to_s
      urls = html.scan(/data-url="([^"]+)"/).map(&.[1])
      urls.should eq(entries.select(&.url.starts_with?("/a/")).map(&.url) + entries.select(&.url.starts_with?("/b/")).map(&.url))
      html.should end_with("</section>\n")
    end
  end

  it "keeps literal template text and repeated slots when stdout breaks" do
    with_report_template("서문\e[31m<%= noir_summary %>중간<%= noir_summary %><%= noir_unknown %>끝") do |home|
      output = File.join(home, "out.html")
      options = create_test_options
      options["output"] = YAML::Any.new(output)
      builder = OutputBuilderHtml.new(options)
      builder.io = sink = ReportSink.new(Errno::EPIPE)
      begin
        builder.print([Endpoint.new("/omitted", "GET")])
        sink.to_s.should eq("서문\e[31m")
        sink.writes.should eq(2)
        saved = File.read(output)
        saved.should start_with("서문<dl")
        saved.should contain("</dl>\n중간<dl")
        saved.should end_with("</dl>\n<%= noir_unknown %>끝\n")
        saved.should_not contain("/omitted")
      ensure
        NoirOutputFiles.reset
      end
    end
  end

  it "does not restart a custom HTML report on a write error" do
    with_report_template("intro<%= noir_endpoints %>") do
      builder = OutputBuilderHtml.new(create_test_options)
      builder.io = sink = ReportSink.new(Errno::ENOSPC)
      expect_raises(IO::Error) { builder.print([] of Endpoint) }
      sink.to_s.should eq("intro")
    end
  end

  it "keeps Postman items in order across batches and closes the collection" do
    builder = OutputBuilderPostman.new(create_test_options)
    builder.io = sink = ReportSink.new
    entries = Array.new(512) { |i| Endpoint.new("/item/#{i}", "GET") }
    entries << Endpoint.new("/last", "ANY")
    builder.print(entries)

    sink.writes.should be > 1
    report = JSON.parse(sink.to_s)
    report.as_h.keys.should eq(%w[info item variable])
    items = report["item"].as_a
    items.first(512).map(&.["name"].as_s).should eq((0...512).map { |i| "GET /item/#{i}" })
    items.skip(512).map(&.["request"]["method"].as_s).should eq(WILDCARD_HTTP_METHODS)
    sink.to_s.should eq(report.to_pretty_json + "\n")
  end

  it "finishes the saved JSON after the pipe closes in the middle of the report" do
    output = File.tempname("noir-report")
    begin
      options = create_test_options
      options["output"] = YAML::Any.new(output)
      builder = OutputBuilderJson.new(options)
      builder.io = sink = ReportSink.new(Errno::EPIPE)
      entries = Array.new(512) { |i| Endpoint.new("/한글/\e[2J/#{i}", "GET") }
      builder.print(entries)

      sink.writes.should eq(2)
      saved = File.read(output)
      saved.should start_with(sink.to_s)
      saved.should_not contain('\e')
      JSON.parse(saved)["endpoints"].as_a.map(&.["url"].as_s).should eq(entries.map(&.url))
    ensure
      NoirOutputFiles.reset
      File.delete?(output)
    end
  end

  it "propagates other write failures" do
    builder = OutputBuilderJson.new(create_test_options)
    builder.io = ReportSink.new(Errno::ENOSPC)
    expect_raises(IO::Error) { builder.print(Array.new(512, Endpoint.new("/test", "GET"))) }
  end

  it "keeps empty TOML documents and the section order and table names of a diff" do
    builder = OutputBuilderToml.new(create_test_options)
    builder.io = IO::Memory.new
    builder.print([] of Endpoint)
    builder.io.to_s.should eq("\n")

    diff = OutputBuilderDiff.new(create_test_options)
    diff.io = IO::Memory.new
    diff.print_toml(diff.diff([] of Endpoint, [] of Endpoint))
    diff.io.to_s.should eq("\n")

    changed = Endpoint.new("/a", "GET")
    changed.push_param(Param.new("id", "1", "query"))
    result = diff.diff([changed, Endpoint.new("/b", "GET")], [Endpoint.new("/a", "GET")])
    diff.analyzer_failures = [AnalyzerFailure.new("example", "failed")]
    diff.io = IO::Memory.new
    diff.print_toml(result)
    report = TOML.parse(diff.io.to_s)
    report.keys.should eq(%w[added changed changes errors])
    report["added"]["endpoint"][0]["url"].as_s.should eq("/b")
    report["changes"]["change"][0]["params_added"][0]["name"].as_s.should eq("id")
    report["errors"][0]["message"].as_s.should eq("failed")
  end

  it "attaches SARIF properties only to the corresponding result" do
    builder = OutputBuilderSarif.new(create_test_options)
    builder.io = IO::Memory.new
    plain = Endpoint.new("/a", "GET")
    plain.ai_context = AIContext.new
    annotated = Endpoint.new("/b", "GET")
    annotated.push_callee(Callee.new("example"))
    builder.print([plain, annotated, plain])
    results = JSON.parse(builder.io.to_s)["runs"][0]["results"]
    results[0]["properties"]?.should be_nil
    results[1]["properties"]["noir"]["callees"][0]["name"].as_s.should eq("example")
    results[2]["properties"]?.should be_nil
  end
end
