require "../../spec_helper"
require "../../../src/output_builder/diff"
require "../../../src/output_builder/json"
require "../../../src/output_builder/sarif"
require "../../../src/output_builder/toml"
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
  sink.largest_write.should be <= IO::DEFAULT_BUFFER_SIZE
  sink.to_s.should end_with("\n")
  sink.to_s.should_not end_with("\n\n")
  sink.to_s.should contain("/café/511")
end

describe "Streaming reports" do
  it "writes many small records in batches and preserves the final newline" do
    entries = Array.new(512) { |i| Endpoint.new("/café/#{i}", "GET") }
    options = create_test_options
    check_report_writes(OutputBuilderJson.new(options), entries)
    check_report_writes(OutputBuilderToml.new(options), entries)
    check_report_writes(OutputBuilderSarif.new(options), entries)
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
