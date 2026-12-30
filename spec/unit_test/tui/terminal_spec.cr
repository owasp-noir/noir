require "spec"
require "../../../src/tui/terminal"

describe Noir::TUI::TimedConsoleInput do
  it "reuses the pending console read after timeouts without dropping a key" do
    input, keyboard = IO.pipe
    begin
      reader = Noir::TUI::TimedConsoleInput.new(input)
      reader.read_timeout = 5.milliseconds
      2.times { expect_raises(IO::TimeoutError) { reader.read_byte } }
      keyboard << "ab"
      keyboard.close
      reader.read_timeout = 3.seconds
      reader.read_byte.should eq('a'.ord)
      reader.read_byte.should eq('b'.ord)
      reader.read_byte.should be_nil
    ensure
      input.close
      keyboard.close
    end
  end
end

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

{% if flag?(:linux) %}
  @[Link("util")]
  lib TuiPty
    fun openpty(master : Int32*, slave : Int32*, name : UInt8*, attrs : LibC::Termios*, size : Void*) : Int32
  end

  describe Noir::TUI::StandardTerminal do
    it "restores a real terminal, cursor, screen and timeout when rendering raises" do
      TuiPty.openpty(out master, out slave, nil, nil, nil).should eq(0)
      keyboard = IO::FileDescriptor.new(master)
      console = IO::FileDescriptor.new(slave)
      begin
        keyboard.read_timeout = 1.second
        console.read_timeout = 3.seconds
        terminal = Noir::TUI::StandardTerminal.new(console, console)
        terminal.interactive?.should be_true
        LibC.tcgetattr(slave, out before).should eq(0)
        expect_raises(IO::Error, "render failed") do
          terminal.raw do
            LibC.tcgetattr(slave, out during).should eq(0)
            during.c_lflag.should_not eq(before.c_lflag)
            terminal.draw(["Noir"])
            raise IO::Error.new("render failed")
          end
        end
        LibC.tcgetattr(slave, out after).should eq(0)
        after.c_lflag.should eq(before.c_lflag)
        after.c_iflag.should eq(before.c_iflag)
        after.c_oflag.should eq(before.c_oflag)
        console.read_timeout.should eq(3.seconds)
        keyboard.gets("\e[?1049l", chomp: false).should eq("\e[?1049h\e[?25l\e[H\e[2JNoir\e[?25h\e[?1049l")
      ensure
        keyboard.close
        console.close
      end
    end
  end
{% end %}
