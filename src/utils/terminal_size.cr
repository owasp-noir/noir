# Query the output device. Commands that support a COLUMNS override apply
# it separately so it cannot hide a live terminal resize.
record Noir::TerminalSize, columns : Int32 = 80, rows : Int32 = 24 do
  {% if flag?(:linux) || flag?(:darwin) || flag?(:freebsd) %}
    lib Terminal
      fun ioctl(fd : Int32, request : LibC::ULong, ...) : Int32
    end

    TIOCGWINSZ = {% if flag?(:linux) %} 0x5413 {% else %} 0x40087468 {% end %}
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
    {% end %}
    new
  end
end
