require "./startup"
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
    if pending = prepare(argv)
      run(*pending)
    end
  end

  def self.run(command : String, args : Array(String))
    case command
    when "scan"    then ScanCommand.run(args)
    when "trace"   then TraceCommand.run(args)
    when "reach"   then ReachCommand.run(args)
    when "query"   then QueryCommand.run(args)
    when "check"   then CheckCommand.run(args)
    when "compare" then CompareCommand.run(strip_global_flags(args))
    when "diff"    then DiffCommand.run(strip_global_flags(args))
    when "tui"     then TuiCommand.run(strip_global_flags(args))
    when "list"    then ListCommand.run(strip_global_flags(args))
    when "cache"   then CacheCommand.run(strip_global_flags(args))
    when "doctor"  then DoctorCommand.run(strip_global_flags(args))
    when "config"  then ConfigCommand.run(strip_global_flags(args))
    when "rules"   then RulesCommand.run(strip_global_flags(args))
    when "help"    then HelpCommand.run(args)
    else
      # Catalog::NAMES guards this branch — should never be reached.
      Noir::CLI.die("Unknown command: #{command}")
    end
  rescue ex : IO::Error
    handle_io_error(ex)
  end
end
