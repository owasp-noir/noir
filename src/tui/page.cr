require "./display"

# The list keeps its own selection and scroll offset while this page is open.
class Noir::TUI::Page
  property offset = 0
  getter limit = 0
  @width = 0
  @wrapped = [] of String

  def initialize(@title : String, @lines : Array(String))
  end

  def screen(columns : Int32, page_size : Int32) : Array(String)
    if @width != columns
      @width = columns
      @wrapped.clear
      @lines.each do |line|
        Noir::TUI::Display.wrap(line, columns) { |part| @wrapped << part }
      end
    end
    @limit = Math.max(0, @wrapped.size - page_size)
    @offset = Math.min(@limit, @offset)
    rows = ["#{@title}  #{@offset + 1}/#{@wrapped.size}"]
    rows.concat(@wrapped[@offset, page_size])
    rows << "Esc back  q quit  ? help  j/k scroll  PgUp/PgDn page"
  end
end
