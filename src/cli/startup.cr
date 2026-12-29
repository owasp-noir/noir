require "./common"
require "./legacy"
require "../models/logger"
require "./commands/completion"
require "./commands/version"
require "./commands/explain"
require "./commands/help"
require "./commands/cache"
require "./commands/config"
require "./commands/doctor"
require "../options"

module Noir::CLI::Router
  # Resolve legacy aliases and global flags once. Help and catalog pages
  # can read their own constants on demand before the registry loads.
  def self.prepare(argv : Array(String)) : Tuple(String, Array(String))?
    # First, before any code can log: stdout belongs to the report.
    Noir::CLI.route_library_logs_to_stderr!
    Noir::CLI.apply_global_color_flag!(argv)
    # Regexes run with PCRE2's UTF check off, so an invalid byte in, say,
    # --pvalue or -u surfaced as an unhandled "UTF-8 error" much later.
    if bad = argv.find { |arg| !arg.valid_encoding? }
      Noir::CLI.die("Argument is not valid UTF-8: #{bad.scrub}")
    end
    argv = Legacy.rewrite(argv)

    if argv.empty?
      HelpCommand.print_top_level
      return
    end

    # Global flags may lead the command line — `noir help` documents them
    # that way — so the verb is the first token past them, not `argv[0]`.
    # Leave leading flags in place. Commands with their own option parser
    # need the original argument order.
    lead = Noir::CLI.verb_index(argv)

    # argv was nothing but global flags. Keep the v0 shape (bare flags mean
    # a scan) so the error names the real problem — the missing path.
    return {"scan", argv} unless head = argv[lead]?

    # `noir -h` / `noir --help` with no other args show the top-level
    # subcommand overview, not scan's full flag dump. (Per-command help
    # is reachable via `noir scan -h`, `noir list -h`, etc.)
    if lead + 1 == argv.size && (head == "-h" || head == "--help")
      HelpCommand.print_top_level
      return
    end

    if !head.starts_with?("-") && Catalog::NAMES.includes?(head)
      # Only a lone help flag is unambiguous. Leave mixed arguments to
      # their parser: --help can be a value or follow a positional --.
      if lead + 2 == argv.size && (argv.last == "-h" || argv.last == "--help")
        HelpCommand.run([head])
        return
      end

      # Drop only the verb without building separate prefix and tail arrays.
      args = argv.dup
      args.delete_at(lead)
      case head
      when "rules"
        # Only local directory queries can finish before network setup.
        # Leave updates to the regular router after the CA store is ready.
        parsed = RulesCommand.parse_argv(strip_global_flags(args))
        return {head, args} unless parsed.action.in?("path", "list")
        RulesCommand.run(parsed)
      when "tui"        then TuiCommand.run(strip_global_flags(args))
      when "list"       then ListCommand.run(strip_global_flags(args))
      when "version"    then VersionCommand.run(strip_global_flags(args))
      when "completion" then CompletionCommand.run(strip_global_flags(args))
      when "explain"    then ExplainCommand.run(strip_global_flags(args))
      when "cache"      then CacheCommand.run(strip_global_flags(args))
      when "config"     then ConfigCommand.run(strip_global_flags(args))
      when "doctor"     then DoctorCommand.run(strip_global_flags(args))
      when "help"       then HelpCommand.run(strip_global_flags(args))
      else
        return {head, args}
      end
      nil
    elsif likely_mistyped_command?(head)
      # A bare word that is neither a known command nor an existing path is
      # almost certainly a mistyped subcommand. Pre-fix this fell through to
      # scan and surfaced the misleading "Base path does not exist: <word>".
      Noir::CLI.die("Unknown command or non-existent path: '#{head}'.#{Noir::CLI.suggestion(head)}\n" \
                    "Run 'noir help' to see commands, or 'noir scan #{head}' to scan a path.")
    else
      # v0 compat: bare flags or an existing positional path → default to scan.
      {"scan", argv}
    end
  rescue ex : IO::Error
    handle_io_error(ex)
  end

  private def self.handle_io_error(ex : IO::Error) : NoReturn
    # A downstream reader closed the pipe (`noir list techs | head`, `noir
    # completion zsh | grep -m1 ...`). The scan path has guarded its own
    # stdout writes for a while (`OutputBuilder#ob_puts`),
    # but the thin subcommands write straight to STDOUT, so `noir list techs
    # | head` printed a full Crystal backtrace over the user's terminal and
    # exited non-zero. Exit quietly, the same way the logger does — and only
    # for a broken pipe: a real write failure (disk full, bad fd) must still
    # surface rather than be laundered into a lying exit(0).
    raise ex unless NoirLogger.broken_pipe?(ex)
    exit(0)
  end

  # True for a first token that looks like a mistyped subcommand: not a flag,
  # not a known command, has no path separator/extension, and doesn't exist on
  # disk. Real scan targets (`./app`, `app.rb`, an existing dir) are excluded
  # so the v0 `noir <path>` shorthand keeps working.
  private def self.likely_mistyped_command?(head : String) : Bool
    return false if head.starts_with?("-")
    return false if Catalog::NAMES.includes?(head)
    return false if head.includes?("/") || head.includes?(".")
    return false if File.exists?(head)
    true
  end

  # Strips the router-consumed `GLOBAL_FLAGS`. `apply_global_color_flag!`
  # already acted on `--no-color`, and `--no-spinner` only means anything to
  # a scan's loading spinner. Neither is meaningful to the thin subcommands,
  # whose "first positional = action/subject" parsers would otherwise misread
  # a leading `--no-color` as the action itself (`Unknown cache action:
  # --no-color`). They're stripped before those commands parse. `scan` is
  # deliberately excluded: its own OptionParser re-reads both flags to thread
  # color/spinner state through NoirRunner, so scan keeps the full argv.
  # Pure helper (no exit/die) so the strip rule stays unit-testable.
  def self.strip_global_flags(args : Array(String)) : Array(String)
    args.reject { |arg| GLOBAL_FLAGS.includes?(arg) }
  end
end
