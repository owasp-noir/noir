require "../../src/tui/terminal"

# Stands in for the real terminal in the `noir tui` specs.
class FakeTerminal
  include Noir::TUI::Terminal

  getter frames = [] of Array(String)
  getter? raw_active = false
  getter keys_read = 0
  property size : Noir::TerminalSize
  @keys : Array(Noir::TUI::Input)

  def initialize(keys, @fail = false, @size = Noir::TerminalSize.new)
    @keys = keys.map(&.as(Noir::TUI::Input))
  end

  def interactive? : Bool
    true
  end

  def draw(lines : Array(String)) : Nil
    @frames << lines
  end

  def raw(& : -> Nil) : Nil
    @raw_active = true
    begin
      yield
    ensure
      @raw_active = false
    end
  end

  def read_key : Noir::TUI::Input?
    raise IO::Error.new("read failed") if @fail
    key = @keys.shift?
    @keys_read += 1 if key
    key
  end
end
