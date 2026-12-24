require "./terminal"

# State of one `noir tui` session. It knows nothing about the real terminal,
# which is what lets the specs drive it.
class Noir::TUI::Session
  # Raw mode turns off the terminal's own signals, so Ctrl-C and Ctrl-D
  # arrive here as characters.
  QUIT_KEYS = {'q', 'Q', '\u0003', '\u0004'}

  getter endpoint_count : Int32

  def initialize(@endpoint_count : Int32)
  end

  def screen : String
    noun = endpoint_count == 1 ? "endpoint" : "endpoints"
    "#{endpoint_count} #{noun} loaded. Press q to quit."
  end

  def run(terminal : Terminal) : Nil
    # Printed before raw mode, where a newline still returns the cursor.
    terminal.puts screen
    terminal.raw do
      while key = terminal.read_key
        break if QUIT_KEYS.includes?(key)
      end
    end
  end
end
