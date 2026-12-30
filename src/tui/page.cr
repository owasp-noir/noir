require "./display"

# The list keeps its own selection and scroll offset while this page is open.
class Noir::TUI::Page
  property offset = 0
  getter limit = 0
  @width = 0
  @wrapped = [] of String
  @starts = [] of Int64

  def initialize(@title : String, @lines : Array(String))
  end

  def screen(columns : Int32, page_size : Int32) : Array(String)
    at_end = @limit > 0 && @offset == @limit
    reflow(columns) if @width != columns
    @limit = Math.max(0, @wrapped.size - page_size)
    @offset = at_end ? @limit : Math.min(@limit, @offset)
    rows = ["#{@title}  #{@offset + 1}/#{@wrapped.size}"]
    rows.concat(@wrapped[@offset, page_size])
    rows << "Esc back  q quit  ? help  j/k scroll  PgUp/PgDn page"
  end

  # A row number changes when wrapping changes. Anchor the viewport to
  # the first visible byte in the escaped text, counting line breaks too.
  private def reflow(columns : Int32) : Nil
    anchor = @starts[@offset]? || 0_i64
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
    @offset = @starts.rindex { |start| start <= anchor } || 0
  end
end
