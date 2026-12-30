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
    # Wide symbols below the CJK blocks (Unicode EastAsianWidth, W).
    when 0x1100..0x115f, 0x231a..0x231b, 0x2329..0x232a, 0x23e9..0x23ec,
         0x23f0, 0x23f3, 0x25fd..0x25fe, 0x2614..0x2615, 0x2648..0x2653,
         0x267f, 0x2693, 0x26a1, 0x26aa..0x26ab, 0x26bd..0x26be, 0x26c4..0x26c5,
         0x26ce, 0x26d4, 0x26ea, 0x26f2..0x26f3, 0x26f5, 0x26fa, 0x26fd, 0x2705,
         0x270a..0x270b, 0x2728, 0x274c, 0x274e, 0x2753..0x2755, 0x2757,
         0x2795..0x2797, 0x27b0, 0x27bf, 0x2b1b..0x2b1c, 0x2b50, 0x2b55,
         0x2e80..0xa4cf, 0xa960..0xa97c,
         0xac00..0xd7a3, 0xf900..0xfaff, 0xfe10..0xfe19, 0xfe30..0xfe6f,
         0xff01..0xff60, 0xffe0..0xffe6, 0x16fe0..0x16fe4, 0x16ff0..0x16ff1,
         0x17000..0x18d08, 0x1aff0..0x1affe, 0x1b000..0x1b2ff, 0x1f004,
         0x1f0cf, 0x1f18e, 0x1f191..0x1f19a, 0x1f1e6..0x1faff,
         0x20000..0x3fffd
      2
    else
      1
    end
  end
end
