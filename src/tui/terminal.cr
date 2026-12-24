# The terminal input and output `noir tui` needs.
module Noir::TUI
  module Terminal
    # Whether someone is there to see the screen and press a key.
    abstract def interactive? : Bool
    abstract def puts(line : String) : Nil
    # Runs the block with unbuffered, unechoed input, then restores the
    # terminal, also when the block raises.
    abstract def raw(& : -> Nil) : Nil
    # nil once the input is closed.
    abstract def read_key : Char?
  end

  class StandardTerminal
    include Terminal

    def initialize(@input : IO::FileDescriptor = STDIN, @output : IO::FileDescriptor = STDOUT)
    end

    def interactive? : Bool
      @input.tty? && @output.tty?
    end

    def puts(line : String) : Nil
      @output.puts line
      @output.flush
    end

    def raw(& : -> Nil) : Nil
      restore_on_terminate
      begin
        @input.raw { yield }
      ensure
        Process.restore_interrupts!
      end
    end

    # `raw` restores in an `ensure`, which a kill signal never reaches.
    private def restore_on_terminate : Nil
      {% if flag?(:win32) %}
        Process.on_terminate do
          @input.cooked!
          exit 130
        end
      {% else %}
        # Not `cooked!`: it sets its own defaults, not the user's settings.
        return unless LibC.tcgetattr(@input.fd, out saved) == 0
        Process.on_terminate do |reason|
          LibC.tcsetattr(@input.fd, LibC::TCSANOW, pointerof(saved))
          exit(reason.interrupted? ? 130 : 143)
        end
      {% end %}
    end

    def read_key : Char?
      # A byte, not `read_char`: a key can send bytes that are not UTF-8,
      # which would raise. Every key handled here is ASCII.
      @input.read_byte.try(&.unsafe_chr)
    end
  end
end
