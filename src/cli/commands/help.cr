require "colorize"
require "../common"
require "../catalog"
require "../../banner"

# `noir help [command]`
#
# `noir help` (no args) prints the top-level overview. This is also
# what `noir` with no arguments and `noir -h` resolve to.
# `noir help scan` (etc.) defers to the matching command's help.
module Noir::CLI::HelpCommand
  # Every verb in `Catalog::NAMES` needs a branch here; the catalog spec
  # runs `noir help <verb>` for each one, so a missing branch fails there
  # instead of becoming a verb that quietly has no help page.
  #
  # Scan's option parser prints help and exits. Calling ScanCommand.run
  # here makes Crystal generate lazy constant reads for the whole scan
  # engine because help is reachable before engine initialization.
  def self.run(argv : Array(String))
    case argv.first?
    when nil, "help", "-h", "--help" then print_top_level
    when "scan"                      then ScanCommand.parse_options(["--help"])
    when "trace"                     then TraceCommand.print_help
    when "reach"                     then ReachCommand.print_help
    when "query"                     then QueryCommand.print_help
    when "check"                     then CheckCommand.print_help
    when "compare"                   then CompareCommand.print_help
    when "diff"                      then DiffCommand.print_help
    when "tui"                       then TuiCommand.print_help
    when "list"                      then ListCommand.print_help
    when "cache"                     then CacheCommand.print_help
    when "doctor"                    then DoctorCommand.print_help
    when "config"                    then ConfigCommand.print_help
    when "rules"                     then RulesCommand.print_help
    when "completion"                then CompletionCommand.print_help
    when "explain"                   then ExplainCommand.print_help
    when "version"                   then VersionCommand.print_help
    else
      Noir::CLI.die("Unknown command: #{argv.first}#{Noir::CLI.suggestion(argv.first)}\nRun `noir help` to see available commands.")
    end
  end

  def self.print_top_level(io : IO = STDOUT, banner_io : IO = STDERR)
    Noir::Banner.print(banner_io)

    cyan = ->(s : String) { Noir::CLI.name(s) }
    green = ->(s : String) { Noir::CLI.section(s) }

    Noir::CLI::HelpText.print(io, <<-HELP)
      #{green.call("USAGE:")}
        noir <command> [arguments] [flags]
        noir [flags]                       # v0-compatible: routes to `noir scan`

      #{command_sections(cyan, green)}

      #{green.call("GLOBAL FLAGS:")}
        --no-color         Strip ANSI color from every command's output (NO_COLOR env also works)
        --no-spinner       Disable loading spinner animations while keeping normal logs
        -v, -V, --version  Print the noir version and exit; after a verb, use `noir version`
                           (a subcommand's own -v is its own — e.g. `noir rules update -v`)
        -h, --help         Show this overview, or, after a verb, that command's help

      Run `noir help <command>` (or `noir <command> -h`) for command-specific flags.
      HELP
  end

  # The command sections, laid out from the catalog's `group`s. The
  # description column is aligned on the widest `verb args` pair across every
  # section, so a new subcommand doesn't need the block re-padded by hand —
  # nor does it need to be added here at all.
  private def self.command_sections(cyan : Proc(String, String), green : Proc(String, String)) : String
    commands = Noir::CLI::Catalog::COMMANDS
    width = commands.max_of { |command| "#{command.name} #{command.usage_args}".size }

    commands.group_by(&.group).map do |group, members|
      header = green.call(members.size == 1 ? "#{group} COMMAND:" : "#{group} COMMANDS:")
      lines = members.map do |command|
        # Padding is measured on the uncolored text: the ANSI escapes around
        # the verb are zero-width on screen but count toward String#size.
        padding = " " * (width - "#{command.name} #{command.usage_args}".size)
        "  #{cyan.call(command.name)} #{command.usage_args}#{padding}  #{command.summary}"
      end
      ([header] + lines).join("\n")
    end.join("\n\n")
  end
end
