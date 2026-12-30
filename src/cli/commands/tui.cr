require "option_parser"
require "../common"
require "../inspect"
require "../../tui/session"
require "../../utils/control_chars"

# `noir tui --from report.json`
#
# An interactive view of a saved report. It reads that one file and never
# scans, so neither the source tree nor the network is touched.
module Noir::CLI::TuiCommand
  def self.run(argv : Array(String), terminal : Noir::TUI::Terminal = Noir::TUI::StandardTerminal.new)
    args = argv.dup
    from : String? = nil
    help = false
    OptionParser.parse(args) do |parser|
      parser.on("-h", "--help", "Show help") { help = true }
      parser.on("--from PATH", "Saved report") { |value| from = value }
    end
    return print_help if help

    path = from
    unless path && args.empty?
      Noir::CLI.die("Usage: noir tui --from report.json", Inspect::EXIT_USAGE)
    end

    # Load first, so a bad report is reported before the terminal changes.
    endpoints = Inspect.load_report(path).first.endpoints

    unless terminal.interactive?
      STDERR.puts "ERROR: noir tui needs an interactive terminal for input and output. Use `noir query --from` in a script."
      exit Inspect::EXIT_USAGE
    end
    Noir::TUI::Session.new(endpoints).run(terminal)
  rescue ex : OptionParser::Exception
    Noir::CLI.die(ControlChars.escape("noir tui: #{ex.message}"), Inspect::EXIT_USAGE)
  end

  def self.print_help(io : IO = STDOUT)
    Noir::CLI::HelpText.print(io, <<-HELP)
      #{Noir::CLI.section("USAGE:")}
        noir tui --from PATH

      Open a saved `noir scan -f json` or `-f jsonl` report in the terminal.
      Nothing is scanned. Input and output must both be interactive.

      #{Noir::CLI.section("KEYS:")}
        Up/Down, j/k           Move one row
        PgUp/PgDn, Home/End    Move by page or jump to the first or last row
        /, m, t, #             Edit route, method, technology or tag
        Enter, Esc, Ctrl-U     Apply an edit, cancel it or clear the input
        r                      Reset all filters
        Enter, Esc             Open endpoint details or go back
        ?, q                   Show keyboard help or quit

      #{Noir::CLI.section("OPTIONS:")}
        --from PATH            The saved report to open (required)

      #{Noir::CLI.section("EXAMPLES:")}
        noir scan ./app -f json -o report.json
        noir tui --from report.json

      #{Noir::CLI.section("EXIT CODES:")}
        0 quit, 2 usage error, unreadable report or no interactive terminal,
        130 interrupted, 143 terminated
      HELP
  end
end
