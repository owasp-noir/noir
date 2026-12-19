require "../../spec_helper"
require "../../../src/cli/router"
require "../../../src/completions"

private def report(path : String, endpoints : Array(Endpoint), errors : Array(AnalyzerFailure)? = [] of AnalyzerFailure, version : Int32? = 1) : Noir::SavedReport
  Noir::SavedReport.new(path, endpoints, errors, version)
end

private def tagged_endpoint : Endpoint
  endpoint = Endpoint.new("/admin", "GET")
  endpoint.add_tag(Tag.new("auth", "login_required", "flask_auth"))
  endpoint
end

describe Noir::CLI::DiffCommand do
  describe ".warnings" do
    it "says nothing about two complete, tagged reports of one version" do
      before = report("a.json", [tagged_endpoint])
      after = report("b.json", [tagged_endpoint])
      Noir::CLI::DiffCommand.warnings(before, after, %w[auth-removed]).should be_empty
    end

    it "names the incomplete input and its errors" do
      before = report("a.json", [Endpoint.new("/a", "GET")], [AnalyzerFailure.new("go_gin", "analyzer raised")])
      after = report("b.json", [Endpoint.new("/a", "GET")])
      Noir::CLI::DiffCommand.warnings(before, after, [] of String).should eq([
        "WARNING: a.json records 1 analyzer error, so endpoints may be missing from it:",
        "  go_gin: analyzer raised",
      ])
    end

    it "says when a report cannot tell whether its scan was complete" do
      before = report("old.json", [Endpoint.new("/a", "GET")], nil, nil)
      after = report("older.json", [Endpoint.new("/a", "GET")], nil, nil)
      Noir::CLI::DiffCommand.warnings(before, after, [] of String).should eq([
        "WARNING: old.json does not record analyzer errors, so whether its scan was complete is unknown.",
        "WARNING: older.json does not record analyzer errors, so whether its scan was complete is unknown.",
      ])
    end

    it "warns when the auth taggers ran on only one side, whatever the gates" do
      before = report("a.json", [tagged_endpoint])
      after = report("b.json", [Endpoint.new("/admin", "GET")])
      lines = Noir::CLI::DiffCommand.warnings(before, after, [] of String)
      lines.should eq(["WARNING: b.json has no tags from the auth taggers. " \
                       "Unless it was saved with -T, auth and access changes cannot be trusted."])
    end

    it "does not take another tagger's or an analyzer's tag for an auth tagger's" do
      endpoint = Endpoint.new("/admin", "GET")
      endpoint.add_tag(Tag.new("sqli", "Suspect parameter", "hunt"))
      endpoint.add_tag(Tag.new("auth", "Protected by @PermitAll", "vaadin_analyzer"))
      lines = Noir::CLI::DiffCommand.warnings(report("a.json", [endpoint]), report("b.json", [tagged_endpoint]), %w[auth-removed])
      lines.size.should eq(1)
      lines[0].should start_with("WARNING: a.json has no tags from the auth taggers.")
    end

    it "warns about untagged reports only when a gate reads the tags" do
      before = report("a.json", [Endpoint.new("/a", "GET")])
      after = report("b.json", [Endpoint.new("/a", "GET")])
      Noir::CLI::DiffCommand.warnings(before, after, %w[added removed]).should be_empty
      lines = Noir::CLI::DiffCommand.warnings(before, after, %w[removed auth-removed access-widened])
      lines.size.should eq(2)
      lines.each(&.should(end_with("--fail-on auth-removed, access-widened cannot be trusted.")))
    end

    it "does not ask an empty report for tags" do
      before = report("a.json", [] of Endpoint)
      after = report("b.json", [tagged_endpoint])
      Noir::CLI::DiffCommand.warnings(before, after, %w[auth-removed]).should be_empty
    end

    it "warns when only one report is versioned" do
      before = report("old.json", [tagged_endpoint], version: nil)
      after = report("new.json", [tagged_endpoint])
      Noir::CLI::DiffCommand.warnings(before, after, [] of String).should eq([
        "WARNING: old.json has no schema_version, so an older Noir wrote it. " \
        "Fields that release did not write can show up as changes against new.json.",
      ])
      Noir::CLI::DiffCommand.warnings(after, before, [] of String).size.should eq(1)
      Noir::CLI::DiffCommand.warnings(before, before, [] of String).should be_empty
    end

    it "escapes control characters from the report" do
      before = report("a.json", [] of Endpoint, [AnalyzerFailure.new("x\e[31m", "y\n")])
      lines = Noir::CLI::DiffCommand.warnings(before, report("b.json", [] of Endpoint), [] of String)
      lines[1].should_not contain('\e')
      lines[1].should_not contain('\n')
    end
  end

  describe ".origin_match" do
    route = ->(project : String, origins : Array(Origin)) do
      details = Details.new
      details.project = project
      details.origins = origins
      Endpoint.new("/a", "GET", details)
    end
    match = ->(before : Noir::SavedReport, after : Noir::SavedReport) do
      origin = Noir::CLI::DiffCommand.origin_match(before, after)
      result = OutputBuilderDiff.new(create_test_options).diff(after.endpoints, before.endpoints, origin: origin)
      {origin, result[:added].size, result[:removed].size}
    end
    current = report("new.json", [route.call("", [Origin.new("python_flask", "source", ".")])])

    it "finds the same route in a report from before origins were recorded" do
      old = report("old.json", [route.call("", [] of Origin)], nil, nil)
      match.call(old, current).should eq({OutputBuilderDiff::OriginMatch::None, 0, 0})
      match.call(current, old).should eq({OutputBuilderDiff::OriginMatch::None, 0, 0})
    end

    it "keeps two projects apart when both reports name them" do
      old = report("old.json", [route.call("a", [] of Origin), route.call("b", [] of Origin)], nil, nil)
      new = report("new.json", [route.call("a", [Origin.new("python_flask", "source", "a")])])
      match.call(old, new).should eq({OutputBuilderDiff::OriginMatch::Project, 0, 1})
    end

    it "matches like a scan diff when both reports record origins" do
      other = report("other.json", [route.call("", [Origin.new("python_flask", "source", "b")])], version: nil)
      match.call(current, other).should eq({OutputBuilderDiff::OriginMatch::Full, 1, 1})
    end
  end

  it "labels each analyzer error with the report it came from" do
    failures = Noir::CLI::DiffCommand.failures(report("old.json", [] of Endpoint, [AnalyzerFailure.new("go_gin", "boom")]))
    failures.map { |failure| {failure.tech, failure.message} }.should eq([{"go_gin", "old.json: boom"}])
  end

  it "documents every flag it accepts" do
    io = IO::Memory.new
    Noir::CLI::DiffCommand.print_help(io)
    help = io.to_s
    Noir::Completions.flags_for("diff").each do |flag|
      next if flag.long.in?("--help", "--no-log", "--no-color", "--no-spinner")
      help.should contain(flag.long)
    end
    Noir::CLI::Catalog::DIFF_FORMATS.each { |format| help.should contain(format) }
  end
end
