require "../utils/terminal_size"

module Noir::TUI
  enum Key
    Up
    Down
    PageUp
    PageDown
    Home
    End
    Escape
    Unknown
    Resize
  end

  alias Input = Key | Char

  module Terminal
    abstract def interactive? : Bool
    abstract def size : Noir::TerminalSize
    abstract def draw(lines : Array(String)) : Nil
    abstract def raw(& : -> Nil) : Nil
    # nil once the input is closed.
    abstract def read_key : Input?
  end

  # The Windows console uses ReadConsoleW, which ignores descriptor timeouts.
  # Keep a single outstanding read across idle resize checks and a lone Esc.
  class TimedConsoleInput
    property read_timeout : Time::Span?
    @result = Channel(UInt8 | Exception?).new(1)
    @waiting = false

    def initialize(@input : IO)
    end

    def read_byte : UInt8?
      unless @waiting
        @waiting = true
        spawn do
          @result.send(@input.read_byte)
        rescue ex
          @result.send(ex)
        end
      end

      result = if delay = @read_timeout
                 select
                 when byte = @result.receive
                   byte
                 when timeout(delay)
                   raise IO::TimeoutError.new("Console read timed out")
                 end
               else
                 @result.receive
               end
      @waiting = false
      raise result if result.is_a?(Exception)
      result
    end
  end

  class StandardTerminal
    include Terminal

    @pending : UInt8?
    @last_size : Noir::TerminalSize?

    def initialize(@input : IO::FileDescriptor = STDIN, @output : IO::FileDescriptor = STDOUT)
    end

    {% if flag?(:win32) %}
      private getter reader : TimedConsoleInput { TimedConsoleInput.new(@input) }
    {% else %}
      private def reader : IO::FileDescriptor
        @input
      end
    {% end %}

    def interactive? : Bool
      @input.tty? && @output.tty?
    end

    def size : Noir::TerminalSize
      @last_size = Noir::TerminalSize.read(@output)
    end

    def draw(lines : Array(String)) : Nil
      # In raw mode a line feed alone leaves the cursor in the same column.
      @output << "\e[H\e[2J#{lines.join("\r\n")}"
      @output.flush
    end

    def raw(& : -> Nil) : Nil
      previous = reader.read_timeout
      restore_on_terminate
      begin
        # A bounded wait lets an idle browser notice a resize without
        # installing a process-wide window-change signal handler.
        reader.read_timeout = 200.milliseconds
        @input.raw do
          @output << "\e[?1049h\e[?25l"
          yield
        ensure
          leave_screen
        end
      ensure
        reader.read_timeout = previous
        Process.restore_interrupts!
      end
    end

    private def leave_screen : Nil
      @output << "\e[?25h\e[?1049l"
      @output.flush
    end

    # A kill signal bypasses the raw block's ensure.
    private def restore_on_terminate : Nil
      {% if flag?(:win32) %}
        Process.on_terminate do
          @input.cooked!
          leave_screen
          exit 130
        end
      {% else %}
        return unless LibC.tcgetattr(@input.fd, out saved) == 0
        Process.on_terminate do |reason|
          LibC.tcsetattr(@input.fd, LibC::TCSANOW, pointerof(saved))
          leave_screen
          exit(reason.interrupted? ? 130 : 143)
        end
      {% end %}
    end

    def read_key : Input?
      loop do
        return next_key
      rescue IO::TimeoutError
        return Key::Resize if @last_size != Noir::TerminalSize.read(@output)
      end
    end

    private def next_key : Input?
      byte = @pending || reader.read_byte
      @pending = nil
      return unless byte
      return escape_key if byte == 0x1b
      return byte.unsafe_chr if byte < 0x80
      utf8_key(byte)
    end

    # A malformed sequence must not consume the next command (e.g. q).
    private def utf8_key(first : UInt8) : Input
      length = case first
               when 0xc2..0xdf then 2
               when 0xe0..0xef then 3
               when 0xf0..0xf4 then 4
               else                 return Key::Unknown
               end
      bytes = Bytes.new(length)
      bytes[0] = first
      (1...length).each do |i|
        byte = reader.read_byte || return Key::Unknown
        unless byte.in?(0x80..0xbf)
          @pending = byte
          return Key::Unknown
        end
        bytes[i] = byte
      end
      text = String.new(bytes)
      text.valid_encoding? ? text[0] : Key::Unknown
    rescue IO::TimeoutError
      Key::Unknown
    end

    # Escape can be a key on its own. Wait briefly for a CSI or SS3
    # sequence, preserving an ordinary key typed right after Escape.
    private def escape_key : Key
      previous = reader.read_timeout
      reader.read_timeout = 50.milliseconds
      prefix = reader.read_byte
      unless prefix == '['.ord || prefix == 'O'.ord
        @pending = prefix
        return Key::Escape
      end

      code = String.build do |io|
        16.times do
          byte = reader.read_byte || break
          io.write_byte(byte)
          break if byte.in?(0x40..0x7e)
        end
      end
      case code
      when "A"             then Key::Up
      when "B"             then Key::Down
      when "5~"            then Key::PageUp
      when "6~"            then Key::PageDown
      when "H", "1~", "7~" then Key::Home
      when "F", "4~", "8~" then Key::End
      else                      Key::Unknown
      end
    rescue IO::TimeoutError
      Key::Escape
    ensure
      reader.read_timeout = previous
    end
  end
end
