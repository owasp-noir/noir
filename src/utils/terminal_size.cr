# Query the output device. Commands that support a COLUMNS override apply
# it separately so it cannot hide a live terminal resize.
record Noir::TerminalSize, columns : Int32 = 80, rows : Int32 = 24 do
  {% if flag?(:linux) || flag?(:darwin) || flag?(:freebsd) %}
    lib Terminal
      fun ioctl(fd : Int32, request : LibC::ULong, ...) : Int32
    end

    TIOCGWINSZ = {% if flag?(:linux) %} 0x5413 {% else %} 0x40087468 {% end %}
  {% elsif flag?(:win32) %}
    lib Terminal
      struct ConsoleScreenBufferInfo
        size : Int16[2]
        cursor : Int16[2]
        attributes : UInt16
        window : Int16[4]
        maximum : Int16[2]
      end

      fun GetConsoleScreenBufferInfo(handle : LibC::HANDLE, info : ConsoleScreenBufferInfo*) : LibC::BOOL
    end
  {% end %}

  def self.read(io : IO) : self
    {% if flag?(:linux) || flag?(:darwin) || flag?(:freebsd) %}
      if io.is_a?(IO::FileDescriptor)
        # struct winsize: rows, columns, x pixels, y pixels.
        size = StaticArray(UInt16, 4).new(0_u16)
        if Terminal.ioctl(io.fd, TIOCGWINSZ, size.to_unsafe) == 0 && size[1] > 0
          return new(size[1].to_i, size[0].zero? ? 24 : size[0].to_i)
        end
      end
    {% elsif flag?(:win32) %}
      if io.is_a?(IO::FileDescriptor) && Terminal.GetConsoleScreenBufferInfo(LibC::HANDLE.new(io.fd), out info) != 0
        # The visible window is an inclusive rectangle inside the scroll buffer.
        left, top, right, bottom = info.window
        return new(right.to_i - left + 1, bottom.to_i - top + 1)
      end
    {% end %}
    new
  end
end
