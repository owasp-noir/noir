require "./common"
require "./legacy"
require "../models/logger"
require "./commands/scan"
require "./commands/trace"
require "./commands/reach"
require "./commands/query"
require "./commands/check"
require "./commands/compare"
require "./commands/diff"
require "./commands/tui"
require "./commands/list"
require "./commands/cache"
require "./commands/doctor"
require "./commands/config"
require "./commands/rules"
require "./commands/completion"
require "./commands/version"
require "./commands/explain"
require "./commands/help"

# Top-level subcommand router.
#
#   noir scan ./app          → ScanCommand
#   noir trace "GET /x" ./app → TraceCommand
#   noir reach users.go ./app → ReachCommand
#   noir query --no-guard ./app → QueryCommand
#   noir diff old.json new.json → DiffCommand
#   noir tui --from r.json   → TuiCommand
#   noir list techs          → ListCommand
#   noir cache info          → CacheCommand
#   noir doctor              → DoctorCommand
#   noir config show         → ConfigCommand
#   noir rules update        → RulesCommand
#   noir completion zsh      → CompletionCommand
#   noir version             → VersionCommand
#   noir explain --format    → ExplainCommand
#   noir help                → HelpCommand
#
# Anything else (including the v0 `noir -b ./app` pattern) routes to
# `scan` — the default — preserving every CI script, GitHub Action,
# Dockerfile entrypoint, and shell alias from v0.x.
module Noir::CLI::Router
  def self.dispatch(argv : Array(String) = ARGV)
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
      HelpCommand.run([] of String)
      return
    end

    # Global flags may lead the command line — `noir help` documents them
    # that way — so the verb is the first token past them, not `argv[0]`.
    # Everything before it is carried along and re-attached below rather
    # than dropped: `scan` re-reads both flags through its own parser.
    lead = Noir::CLI.verb_index(argv)
    globals = argv[0...lead]
    rest = argv[lead..]

    # argv was nothing but global flags. Keep the v0 shape (bare flags mean
    # a scan) so the error names the real problem — the missing path.
    if rest.empty?
      ScanCommand.run(argv)
      return
    end

    head = rest.first

    # `noir -h` / `noir --help` with no other args show the top-level
    # subcommand overview, not scan's full flag dump. (Per-command help
    # is reachable via `noir scan -h`, `noir list -h`, etc.)
    if rest.size == 1 && (head == "-h" || head == "--help")
      HelpCommand.run([] of String)
      return
    end

    if !head.starts_with?("-") && Catalog::NAMES.includes?(head)
      route(head, globals + rest[1..])
    elsif likely_mistyped_command?(head)
      # A bare word that is neither a known command nor an existing path is
      # almost certainly a mistyped subcommand. Pre-fix this fell through to
      # scan and surfaced the misleading "Base path does not exist: <word>".
      Noir::CLI.die("Unknown command or non-existent path: '#{head}'.#{Noir::CLI.suggestion(head)}\n" \
                    "Run 'noir help' to see commands, or 'noir scan #{head}' to scan a path.")
    else
      # v0 compat: bare flags or an existing positional path → default to scan.
      ScanCommand.run(argv)
    end
  rescue ex : IO::Error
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

  private def self.route(command : String, args : Array(String))
    case command
    when "scan"       then ScanCommand.run(args)
    when "trace"      then TraceCommand.run(args)
    when "reach"      then ReachCommand.run(args)
    when "query"      then QueryCommand.run(args)
    when "check"      then CheckCommand.run(args)
    when "compare"    then CompareCommand.run(strip_global_flags(args))
    when "diff"       then DiffCommand.run(strip_global_flags(args))
    when "tui"        then TuiCommand.run(strip_global_flags(args))
    when "list"       then ListCommand.run(strip_global_flags(args))
    when "cache"      then CacheCommand.run(strip_global_flags(args))
    when "doctor"     then DoctorCommand.run(strip_global_flags(args))
    when "config"     then ConfigCommand.run(strip_global_flags(args))
    when "rules"      then RulesCommand.run(strip_global_flags(args))
    when "completion" then CompletionCommand.run(strip_global_flags(args))
    when "version"    then VersionCommand.run(strip_global_flags(args))
    when "explain"    then ExplainCommand.run(strip_global_flags(args))
    when "help"       then HelpCommand.run(strip_global_flags(args))
    else
      # Catalog::NAMES guards this branch — should never be reached.
      Noir::CLI.die("Unknown command: #{command}")
    end
  end
end
