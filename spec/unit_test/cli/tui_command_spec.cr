require "spec"
require "../../../src/cli/commands/tui"
require "../../support/fake_terminal"

private def open_report(content : String) : Array(String)
  report = File.tempfile("noir-tui", ".json") { |file| file << content }
  begin
    terminal = FakeTerminal.new(['q'])
    Noir::CLI::TuiCommand.run(["--from", report.path], terminal)
    terminal.raw_active?.should be_false
    terminal.lines
  ensure
    report.delete
  end
end

describe Noir::CLI::TuiCommand do
  endpoints = [Endpoint.new("/users", "GET"), Endpoint.new("/users", "POST")]

  it "shows how many endpoints a saved json report holds" do
    open_report({"endpoints" => endpoints}.to_json)
      .should eq(["2 endpoints loaded. Press q to quit."])
  end

  it "reads a jsonl report" do
    open_report(endpoints.map(&.to_json).join('\n'))
      .should eq(["2 endpoints loaded. Press q to quit."])
  end
end
