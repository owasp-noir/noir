require "./terminal"
require "./filters"
require "./detail"
require "./page"

module Noir::TUI
  class Session
    INTERRUPTS = {'\u0003', '\u0004'}
    HELP       = [
      "Navigation",
      "  Up / k, Down / j    Move one row",
      "  PgUp / b, PgDn / Space    Move one page",
      "  Home / g, End / G    Jump to first or last",
      "  Enter    Open endpoint details",
      "  Esc / Backspace    Back to the previous view",
      "",
      "Filters",
      "  /    Route substring or glob",
      "  m    HTTP method",
      "  t    Technology",
      "  #    Tag",
      "  Separate alternatives with commas, except in routes.",
      "  Enter applies an edit. Esc cancels it.",
      "  Backspace deletes a character. Ctrl-U clears the input.",
      "  r    Reset all filters",
      "",
      "?    Toggle help",
      "q    Quit outside the editor",
      "Ctrl-C / Ctrl-D    Quit from any view",
    ]

    getter selection = 0
    getter offset = 0
    @page_size = 1
    @too_small = false

    @filters = Filters.new
    @matches : Array(Int32)
    @anchor = 0
    @detail : Page?
    @help : Page?

    def initialize(@endpoints : Array(Endpoint))
      @matches = @filters.matching_indices(@endpoints)
    end

    def run(terminal : Terminal) : Nil
      terminal.raw do
        size = terminal.size
        loop do
          terminal.draw(screen(size))
          key = terminal.read_key || break
          previous = size
          size = terminal.size
          next if key == Key::Resize
          # A real key can arrive before the idle resize check. Recompute
          # the editor guard and scroll limits before applying that key.
          screen(size) if size != previous
          break unless handle(key)
        end
      end
    end

    def handle(key : Input) : Bool
      return false if INTERRUPTS.includes?(key)
      return @filters.editing? || (key != 'q' && key != 'Q') if @too_small
      if @filters.editing?
        refilter if @filters.edit(key)
      elsif key == 'q' || key == 'Q'
        return false
      elsif key == '?'
        @help = @help ? nil : help_page
      elsif page = @help || @detail
        if key == Key::Escape || key == '\u007f' || key == '\b'
          if @help
            @help = nil
          else
            @detail = nil
          end
        else
          page.offset = destination(key, page.offset, page.limit)
        end
      else
        handle_list(key)
      end
      true
    end

    private def help_page : Page
      lines = @filters.descriptions
      lines << "" unless lines.empty?
      Page.new("Keyboard help", lines.concat(HELP))
    end

    private def handle_list(key : Input) : Nil
      if key == '\r' || key == '\n'
        if index = @matches[@selection]?
          @detail = Page.new("Endpoint", Detail.lines(@endpoints[index]))
        end
      elsif key.is_a?(Char) && Filters::LABELS.has_key?(key)
        @filters.start(key)
      elsif key == 'r'
        refilter if @filters.clear
      else
        @selection = destination(key, @selection, @matches.size - 1)
      end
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
      @too_small = size.rows < 3 || size.columns < 12
      if @too_small
        return [] of String if size.rows <= 0 || size.columns <= 0
        hint = @filters.editing? ? "Ctrl-C quit" : "q quit"
        return [Display.clip("#{hint}  Resize window", size.columns)]
      end

      @page_size = size.rows - 2
      lines = if page = @help || @detail
                page.screen(size.columns, @page_size)
              else
                list(size.columns)
              end
      lines.map! { |line| Display.clip(line, size.columns) }
    end

    private def list(columns : Int32) : Array(String)
      count = @matches.size
      summary = @filters.summary
      position = "#{count.zero? ? 0 : @selection + 1}/#{count}"
      title = columns >= 44 ? "Noir  |  Endpoints  #{position}" : position
      title += "  |  #{count}/#{@endpoints.size} matches" if summary
      lines = [title]
      if summary
        if @page_size > 1
          if Display.clip(summary, columns) != summary
            summary = "#{Display.clip(summary, columns - 5)}... ?"
          end
          lines << summary
          @page_size -= 1
        else
          lines[0] += "  #{summary}"
        end
      end

      # Keep the current row visible without scrolling the list until the
      # selection crosses an edge. Fill the page at the end of a report.
      @offset = @offset.clamp(Math.max(0, @selection - @page_size + 1), @selection)
      @offset = Math.min(@offset, Math.max(0, count - @page_size))
      if count.zero?
        lines << if @endpoints.empty?
          "No endpoints in this report."
        elsif columns < 24
          "r reset (no matches)"
        else
          "No matches. Press r to reset filters."
        end
      end
      (@offset...Math.min(count, @offset + @page_size)).each do |index|
        endpoint = @endpoints[@matches[index]]
        tech = Noir::CLI::Inspect.technologies(endpoint).join(", ")
        method = columns < 32 ? endpoint.method : endpoint.method.ljust(7)
        row = "#{index == @selection ? '>' : ' '} #{method} #{endpoint.url}"
        row += "  [#{tech}]" unless tech.empty?
        lines << row
      end
      lines << footer(columns)
    end

    private def footer(columns : Int32) : String
      if prompt = @filters.prompt
        # Keep the insertion point visible for long searches.
        tail = Display.clip(prompt.reverse, columns).reverse
        return tail if tail != prompt
        return "#{tail}  Enter apply  Esc cancel  Ctrl-U clear"
      end
      return "? help  q quit" if columns < 32
      return "? help  q quit  / find  r reset" if columns < 58
      return "? help  q quit  j/k move  Enter details  / find  r reset" if columns < 80
      "? help  q quit  j/k move  Enter open  / find  m method  t tech  # tag  r reset"
    end
  end
end
