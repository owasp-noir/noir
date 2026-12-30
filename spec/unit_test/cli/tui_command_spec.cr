require "spec"
require "../../../src/cli/commands/tui"
require "../../support/fake_terminal"

private def open_report(content : String) : Array(String)
  report = File.tempfile("noir-tui", ".json") { |file| file << content }
  begin
    terminal = FakeTerminal.new(['q'])
    Noir::CLI::TuiCommand.run(["--from", report.path], terminal)
    terminal.raw_active?.should be_false
    terminal.frames.first
  ensure
    report.delete
  end
end

describe Noir::CLI::TuiCommand do
  endpoints = [Endpoint.new("/users", "GET"), Endpoint.new("/users", "POST")]

  it "shows how many endpoints a saved json report holds" do
    open_report({"endpoints" => endpoints}.to_json)
      .first.should contain("1/2")
  end

  it "reads a jsonl report" do
    open_report(endpoints.map(&.to_json).join('\n'))
      .first.should contain("1/2")
  end
end

# Make the file unavailable after loading. The report's source paths don't
# exist either, so nothing on disk can answer a subsequent query.
private class OfflineTerminal < FakeTerminal
  def initialize(@path : String)
    super("mPOST\rr/books\rq".chars)
  end

  def read_key : Noir::TUI::Input?
    File.delete(@path) if keys_read.zero?
    super
  end
end

describe Noir::CLI::TuiCommand do
  it "filters and resets after the original file disappears" do
    fixture = File.join(__DIR__, "..", "tui", "fixtures", "report.json")
    report = File.tempfile("noir-tui", ".json") { |file| file << File.read(fixture) }
    begin
      terminal = OfflineTerminal.new(report.path)
      Noir::CLI::TuiCommand.run(["--from", report.path], terminal)
      terminal.frames[6].first.should contain("2/5 matches")
      terminal.frames.last.first.should contain("3/5 matches")
      terminal.frames.last[3].should start_with("> POST")
    ensure
      File.delete?(report.path)
    end
  end
end
