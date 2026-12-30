require "./terminal"
require "./filters"
require "../utils/control_chars"

module Noir::TUI
  class Session
    INTERRUPTS = {'\u0003', '\u0004'}

    getter selection = 0
    getter offset = 0
    @page_size = 1

    @filters = Filters.new
    @matches : Array(Int32)
    @anchor = 0

    def initialize(@endpoints : Array(Endpoint))
      @matches = @filters.matching_indices(@endpoints)
    end

    def run(terminal : Terminal) : Nil
      terminal.raw do
        loop do
          terminal.draw(screen(terminal.size))
          key = terminal.read_key
          break unless key && handle(key)
        end
      end
    end

    def handle(key : Input) : Bool
      return false if INTERRUPTS.includes?(key)
      if @filters.editing?
        refilter if @filters.edit(key)
      elsif key == 'q' || key == 'Q'
        return false
      elsif key.is_a?(Char) && Filters::LABELS.has_key?(key)
        @filters.start(key)
      elsif key == 'r'
        @filters.clear
        refilter
      else
        @selection = destination(key, @selection, @matches.size - 1)
      end
      true
    end

    # Endpoint equality deliberately ignores some report metadata. Use the
    # original row number, even across a search that temporarily matches none.
    private def refilter : Nil
      @anchor = @matches[@selection]? || @anchor
      @matches = @filters.matching_indices(@endpoints)
      @selection = @matches.index(@anchor) || 0
    end

    private def destination(key : Input, current : Int32, last : Int32) : Int32
      target = case key
               when Key::Up, 'k'       then current - 1
               when Key::Down, 'j'     then current + 1
               when Key::PageUp, 'b'   then current - @page_size
               when Key::PageDown, ' ' then current + @page_size
               when Key::Home, 'g'     then 0
               when Key::End, 'G'      then last
               else                         current
               end
      target.clamp(0, Math.max(0, last))
    end

    def screen(size : Noir::TerminalSize) : Array(String)
      summary = @filters.summary
      @page_size = Math.max(1, size.rows - (summary ? 3 : 2))
      count = @matches.size
      # Keep the current row visible without scrolling the list until the
      # selection crosses an edge. Fill the page at the end of a report.
      @offset = @offset.clamp(Math.max(0, @selection - @page_size + 1), @selection)
      @offset = Math.min(@offset, Math.max(0, count - @page_size))

      lines = ["Noir  |  Endpoints  #{count.zero? ? 0 : @selection + 1}/#{count}"]
      lines[0] += "  |  #{count}/#{@endpoints.size} matches" if summary
      lines << summary if summary
      if count.zero?
        lines << (@endpoints.empty? ? "No endpoints in this report." : "No matches. Press r to reset filters.")
      end
      (@offset...Math.min(count, @offset + @page_size)).each do |index|
        endpoint = @endpoints[@matches[index]]
        tech = Noir::CLI::Inspect.technologies(endpoint).join(", ")
        row = "#{index == @selection ? '>' : ' '} #{endpoint.method.ljust(7)} #{endpoint.url}"
        row += "  [#{tech}]" unless tech.empty?
        lines << row
      end
      if prompt = @filters.prompt
        lines << "#{prompt}  Enter apply  Esc cancel  Ctrl-U clear"
      else
        lines << "j/k move  / route  m method  t tech  # tag  r reset  q quit"
      end
      lines.first(size.rows).map { |line| ControlChars.escape(line)[0, size.columns] }
    end
  end
end
