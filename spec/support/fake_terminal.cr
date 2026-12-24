require "../../src/tui/terminal"

# Stands in for the real terminal in the `noir tui` specs.
class FakeTerminal
  include Noir::TUI::Terminal

  getter lines = [] of String
  getter? raw_active = false
  getter keys_read = 0

  def initialize(@keys : Array(Char), @fail = false)
  end

  def interactive? : Bool
    true
  end

  def puts(line : String) : Nil
    @lines << line
  end

  def raw(& : -> Nil) : Nil
    @raw_active = true
    begin
      yield
    ensure
      @raw_active = false
    end
  end

  def read_key : Char?
    raise IO::Error.new("read failed") if @fail
    key = @keys.shift?
    @keys_read += 1 if key
    key
  end
end
