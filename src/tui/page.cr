require "./display"

# The list keeps its own selection and scroll offset while this page is open.
class Noir::TUI::Page
  getter offset = 0
  getter limit = 0
  @width = 0
  @wrapped = [] of String
  @starts = [] of Int64
  @anchor : Int64? = 0_i64

  def initialize(@title : String, @lines : Array(String))
  end

  # Only scrolling changes the anchor. Rounding to a wrapped row on every
  # resize would drift upwards. A nil anchor keeps the last line in view.
  def offset=(row : Int32)
    @offset = row.clamp(0, @limit)
    @anchor = @limit > 0 && @offset == @limit ? nil : @starts[@offset]? || 0_i64
  end

  def screen(columns : Int32, page_size : Int32) : Array(String)
    reflow(columns) if @width != columns
    @limit = Math.max(0, @wrapped.size - page_size)
    @offset = if anchor = @anchor
                after = @starts.bsearch_index { |start| start > anchor } || @starts.size
                (after - 1).clamp(0, @limit)
              else
                @limit
              end
    rows = ["#{@title}  #{@offset + 1}/#{@wrapped.size}"]
    rows.concat(@wrapped[@offset, page_size])
    rows << "Esc back  q quit  ? help  j/k scroll  PgUp/PgDn page"
  end

  # A row number changes when wrapping changes. Anchor the viewport to
  # the first visible byte in the escaped text, counting line breaks too.
  private def reflow(columns : Int32) : Nil
    @width = columns
    @wrapped.clear
    @starts.clear
    position = 0_i64
    @lines.each do |line|
      Noir::TUI::Display.wrap(line, columns) do |part|
        @starts << position
        @wrapped << part
        position += part.bytesize
      end
      position += 1
    end
  end
end
