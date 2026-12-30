require "spec"
require "../../../src/tui/terminal"

describe Noir::TUI::StandardTerminal do
  it "reads bytes that are not UTF-8 without raising" do
    input, keyboard = IO.pipe
    begin
      keyboard.write(Bytes[0xff, 0xc3, 'q'.ord])
      keyboard.close
      terminal = Noir::TUI::StandardTerminal.new(input)
      Array.new(3) { terminal.read_key }.should eq(['\u00ff', '\u00c3', 'q'])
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
