require "./terminal"
require "../cli/inspect"
require "../utils/control_chars"

module Noir::TUI
  class Session
    QUIT_KEYS = {'q', 'Q', '\u0003', '\u0004'}

    getter selection = 0
    getter offset = 0
    @page_size = 1

    def initialize(@endpoints : Array(Endpoint))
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
      return false if QUIT_KEYS.includes?(key)
      @selection = destination(key, @selection, @endpoints.size - 1)
      true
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
      @page_size = Math.max(1, size.rows - 2)
      count = @endpoints.size
      # Keep the current row visible without scrolling the list until the
      # selection crosses an edge. Fill the page at the end of a report.
      @offset = @offset.clamp(Math.max(0, @selection - @page_size + 1), @selection)
      @offset = Math.min(@offset, Math.max(0, count - @page_size))

      lines = ["Noir  |  Endpoints  #{count.zero? ? 0 : @selection + 1}/#{count}"]
      lines << "No endpoints in this report." if count.zero?
      (@offset...Math.min(count, @offset + @page_size)).each do |index|
        endpoint = @endpoints[index]
        tech = Noir::CLI::Inspect.technologies(endpoint).join(", ")
        row = "#{index == @selection ? '>' : ' '} #{endpoint.method.ljust(7)} #{endpoint.url}"
        row += "  [#{tech}]" unless tech.empty?
        lines << row
      end
      lines << "j/k move  PgUp/PgDn page  g/G first/last  q quit"
      lines.first(size.rows).map { |line| ControlChars.escape(line)[0, size.columns] }
    end
  end
end
