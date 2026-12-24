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
end
