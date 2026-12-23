require "spec"
require "../../../src/tui/session"
require "../../support/fake_terminal"

describe Noir::TUI::Session do
  it "shows the endpoint count and the quit action" do
    Noir::TUI::Session.new(0).screen.should eq("0 endpoints loaded. Press q to quit.")
    Noir::TUI::Session.new(1).screen.should eq("1 endpoint loaded. Press q to quit.")
  end

  it "quits on q, Ctrl-C and Ctrl-D, ignoring other keys" do
    Noir::TUI::Session::QUIT_KEYS.each do |quit|
      terminal = FakeTerminal.new(['x', 'j', quit, 'z'])
      Noir::TUI::Session.new(2).run(terminal)
      terminal.keys_read.should eq(3)
      terminal.raw_active?.should be_false
    end
  end

  it "ends when the input closes" do
    terminal = FakeTerminal.new([] of Char)
    Noir::TUI::Session.new(2).run(terminal)
    terminal.raw_active?.should be_false
  end

  it "restores the terminal when reading fails" do
    terminal = FakeTerminal.new([] of Char, fail: true)
    expect_raises(IO::Error) { Noir::TUI::Session.new(2).run(terminal) }
    terminal.raw_active?.should be_false
  end
end
