require "../utils/control_chars"

# Escaping for text that goes into a GitHub-flavored Markdown table cell.
# Shared by `-f markdown-table` and the markdown diff report, which both put
# repo-derived strings (routes, param names) into table rows.
module OutputBuilderMarkdownCell
  # A code span's opening delimiter must be longer than the longest backtick
  # run inside it (CommonMark), or a backtick in a param name closes the span
  # early: ``md`tick (query)`` rendered as the code "md", then loose text, then
  # a stray backtick that ran on into the rest of the row. Content that starts
  # or ends with a backtick is padded with a space, which CommonMark strips
  # exactly one of, so the backtick survives as content.
  private def markdown_code_span(content : String) : String
    String.build { |io| write_code_span(io, content) }
  end

  private def write_code_span(io : IO, content : String) : Nil
    unless content.includes?('`')
      io << '`' << content << '`'
      return
    end

    longest = run = 0
    content.each_byte do |byte|
      if byte == '`'.ord
        run += 1
        longest = Math.max(longest, run)
      else
        run = 0
      end
    end

    fence = "`" * (longest + 1)
    pad = content.starts_with?('`') || content.ends_with?('`') ? " " : ""
    io << fence << pad << content << pad << fence
  end

  # Cells rendered as inline text rather than inside a code span (the
  # protocol column, the diff report's file location). Prefer a code span for
  # anything route-like; where a cell stays text, a backtick would open a span
  # of its own, and a value like `[Approve](https://evil.example/login)`
  # rendered in a PR comment as a link (`![x](…)` as an embedded image), so
  # inline-syntax characters are backslash-escaped — which only works outside
  # a code span, hence the separate escape maps. With `[`/`]`
  # escaped no link or image can open, so `(`, `)` and `!` stay as they are.
  private def sanitize_text_cell(content : String) : String
    content.each_char do |char|
      if TEXT_ESCAPES.has_key?(char) || ControlChars.control?(char)
        return ControlChars.escape(content.gsub(TEXT_ESCAPES))
      end
    end
    content
  end

  # Sanitizer for content rendered inside code spans. CommonMark does not
  # recognize HTML entity references or backslash escapes inside code spans
  # (§6.1/§6.3), so `<`, `>`, and `\` must remain literal. Only table column
  # delimiters (`|`) and line breaks (`\r`, `\n`) are escaped/normalized.
  #
  # Any other control character is shown as `\xNN` (`ControlChars`), here
  # and in `sanitize_text_cell`: the table is printed to a terminal as
  # often as it is pasted into a PR.
  private def sanitize_code_span_cell(content : String) : String
    return content unless content.includes?('|') || ControlChars.may_contain?(content)

    ControlChars.escape(content.gsub(CODE_ESCAPES))
  end

  private CODE_ESCAPES = {'|' => "\\|", '\r' => "", '\n' => " "}

  private TEXT_ESCAPES = CODE_ESCAPES.merge({
    '\\' => "\\\\", '&' => "&amp;", '<' => "&lt;", '>' => "&gt;",
    '`' => "\\`", '[' => "\\[", ']' => "\\]", '*' => "\\*", '_' => "\\_", '~' => "\\~",
  })

  private def markdown_ownership(ownership : Array(CodeOwnership)?) : String
    return "-" unless ownership && !ownership.empty?

    ownership.join("<br>") do |entry|
      owners = entry.owners.join(", ") { |owner| markdown_code_span(sanitize_code_span_cell(owner)) }
      path = markdown_code_span(sanitize_code_span_cell(entry.path))
      "#{owners} (#{path})"
    end
  end
end
