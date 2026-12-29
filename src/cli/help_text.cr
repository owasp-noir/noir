# Only help pages go through this formatter. In particular, terminal width
# must never change generated shell scripts or machine-readable output.
module Noir::CLI::HelpText
  extend self

  {% if flag?(:linux) || flag?(:darwin) || flag?(:freebsd) %}
    lib Terminal
      fun ioctl(fd : Int32, request : LibC::ULong, ...) : Int32
    end

    TIOCGWINSZ = {% if flag?(:linux) %} 0x5413 {% else %} 0x40087468 {% end %}
  {% end %}

  # Respect an explicit width even when redirecting help. Otherwise leave
  # pipes alone and query the destination terminal, not the input stream.
  def width(io : IO) : Int32?
    if columns = ENV["COLUMNS"]?.try(&.to_i?)
      return columns if columns > 0
    end
    return unless io.tty?

    {% if flag?(:linux) || flag?(:darwin) || flag?(:freebsd) %}
      if io.is_a?(IO::FileDescriptor)
        # struct winsize: rows, columns, x pixels, y pixels.
        size = StaticArray(UInt16, 4).new(0_u16)
        if Terminal.ioctl(io.fd, TIOCGWINSZ, size.to_unsafe) == 0 && size[1] > 0
          return size[1].to_i
        end
      end
    {% end %}
    80
  end

  def print(io : IO, text : String, columns : Int32? = width(io)) : Nil
    unless columns && columns > 0
      io.puts text
      return
    end
    text.each_line { |line| print_line(io, line, columns) }
  end

  private def visible(text : String) : Int32
    return text.size unless text.includes?('\e')
    text.gsub(/\e\[[\d;]*m/, "").size
  end

  private def print_line(io : IO, line : String, columns : Int32) : Nil
    body = line.lstrip
    indent = line.size - body.size
    # OptionParser indents continuation rows (including format tables)
    # by 37 spaces. Reclaim that space when a column gets too narrow.
    indent = Math.min(4, columns // 4) if indent > columns // 2
    label, gap, description = body.includes?("  ") ? body.partition(/ {2,}/) : {body, "", ""}
    column = indent + visible(label) + gap.size
    if column + visible(description) <= columns && (gap.empty? || column <= columns // 2)
      io << " " * indent
      io.puts body
      return
    end

    if !gap.empty? && column <= columns // 2
      io << " " * indent << label << gap
      wrap(io, description, columns, column)
    else
      io << " " * indent
      wrap(io, label, columns, indent)
      unless gap.empty?
        indent = Math.min(indent + 2, columns // 4)
        io << " " * indent
        wrap(io, description, columns, indent)
      end
    end
  end

  private def wrap(io : IO, text : String, columns : Int32, indent : Int32) : Nil
    used = indent
    text.split do |word|
      length = visible(word)
      if used > indent
        if used + 1 + length > columns
          io << '\n' << " " * indent
          used = indent
        else
          io << ' '
          used += 1
        end
      end
      if length <= columns - indent
        io << word
        used += length
      elsif !word.includes?('\e')
        # Plain paths need no match object per character. Keep UTF-8
        # characters whole even when the terminal is one column wide.
        word.each_char do |char|
          if used == columns
            io << '\n' << " " * indent
            used = indent
          end
          io << char
          used += 1
        end
      else
        # A single long flag or path. Never split a color escape.
        word.scan(/\e\[[\d;]*m|./) do |match|
          token = match[0]
          unless token.starts_with?('\e')
            if used == columns
              io << '\n' << " " * indent
              used = indent
            end
            used += 1
          end
          io << token
        end
      end
    end
    io.puts
  end
end
