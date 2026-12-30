require "../utils/control_chars"

# All report text reaches the terminal through these helpers. Count terminal
# cells instead of bytes and keep combining marks and emoji sequences together.
module Noir::TUI::Display
  extend self

  def clip(line : String, columns : Int32) : String
    return "" if columns <= 0
    wrap(line, columns) { |part| return part }
    ""
  end

  def wrap(line : String, columns : Int32, & : String ->) : Nil
    text = ControlChars.escape(line)
    if text.bytesize <= columns
      yield text
      return
    end

    start = bytes = used = 0
    text.each_grapheme do |cluster|
      width = cells(cluster)
      if used + width > columns
        yield text.byte_slice(start, bytes)
        start += bytes
        bytes = used = 0
      end
      bytes += cluster.bytesize
      used += width
    end
    yield text.byte_slice(start, bytes) if bytes > 0
  end

  # Common wide and fullwidth blocks. Ambiguous-width characters default
  # to one cell, independent of the process locale.
  private def cells(cluster : String::Grapheme) : Int32
    text = cluster.to_s
    char = text[0]
    return 1 if char.ascii? && cluster.size == 1
    return 0 if char.mark?
    return 2 if text.includes?('\ufe0f')
    case char.ord
    when 0x1100..0x115f, 0x2329..0x232a, 0x2e80..0xa4cf, 0xa960..0xa97c,
         0xac00..0xd7a3, 0xf900..0xfaff, 0xfe10..0xfe19, 0xfe30..0xfe6f,
         0xff01..0xff60, 0xffe0..0xffe6, 0x1b000..0x1b2ff, 0x1f1e6..0x1faff,
         0x20000..0x3fffd
      2
    else
      1
    end
  end
end
