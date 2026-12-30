require "spec"
require "../../../src/tui/terminal"

describe Noir::TUI::StandardTerminal do
  it "decodes UTF-8 and skips invalid bytes without swallowing the next command" do
    input, keyboard = IO.pipe
    begin
      keyboard << "도📚"
      keyboard.write(Bytes[0xff, 0xc3, 'q'.ord])
      keyboard.close
      terminal = Noir::TUI::StandardTerminal.new(input)
      terminal.read_key.should eq('도')
      terminal.read_key.should eq('📚')
      2.times { terminal.read_key.should eq(Noir::TUI::Key::Unknown) }
      terminal.read_key.should eq('q')
      terminal.read_key.should be_nil
    ensure
      input.close
      keyboard.close
    end
  end

  it "decodes cursor keys, consumes unknown sequences and preserves keys after Escape" do
    input, keyboard = IO.pipe
    begin
      keyboard << "\e[A\eOB\e[5~\e[6~\e[H\e[4~\e[C\eq"
      keyboard.close
      terminal = Noir::TUI::StandardTerminal.new(input)
      expected = [Noir::TUI::Key::Up, Noir::TUI::Key::Down, Noir::TUI::Key::PageUp,
                  Noir::TUI::Key::PageDown, Noir::TUI::Key::Home, Noir::TUI::Key::End,
                  Noir::TUI::Key::Unknown, Noir::TUI::Key::Escape, 'q']
      expected.each { |key| terminal.read_key.should eq(key) }
      terminal.read_key.should be_nil
      input.read_timeout.should be_nil
    ensure
      input.close
      keyboard.close
    end
  end
end
