# The `noir` command surface: which top-level verbs exist, what each one
# does, and the fixed vocabulary that follows it.
#
# Every consumer reads it from here — the router's dispatch, each command's
# `-h` page, `noir help`, and the zsh/bash/fish/elvish completion
# generators. Before this module the same six lists were written out in as
# many places (the router's verb list, `noir help`'s target list, each
# command's `ACTIONS`, and once per shell in `completions.cr`), with nothing linking
# them: a renamed action stayed "valid" in three completion scripts, and a
# new subcommand had to be remembered in six files or it silently went
# uncompleted.
module Noir::CLI::Catalog
  # Sub-action vocabularies. Each command module re-exports the one it owns,
  # so `CacheCommand::ACTIONS` still reads naturally at its use site while
  # the list itself lives in one place.
  GLOBAL_FLAGS    = %w[--no-color --no-spinner]
  LIST_FORMATS    = %w[text json yaml]
  INSPECT_FORMATS = %w[jsonl json text]
  CHECK_FORMATS   = %w[text json]
  COMPARE_FORMATS = %w[text json]
  DIFF_FORMATS    = %w[plain json yaml toml markdown-table sarif]
  LIST_SUBJECTS   = %w[techs taggers formats]
  CACHE_ACTIONS   = %w[info clear purge]
  CONFIG_ACTIONS  = %w[show edit init path]
  RULES_ACTIONS   = %w[list update path]
  EXPLAIN_TOPICS  = %w[--format config exit-codes]
  SHELLS          = %w[zsh bash fish elvish]

  # One top-level verb.
  #
  # `actions` is the fixed set of words that may follow the verb; it doubles
  # as the argument shape shown by `noir help` (`cache info | clear |
  # purge`). `args` overrides that for verbs whose argument isn't a fixed
  # vocabulary.
  #
  # `group` is the `noir help` section the verb is listed under; sections
  # print in the order their first verb appears in `COMMANDS`.
  record Command,
    name : String,
    group : String,
    summary : String,
    actions : Array(String) = [] of String,
    args : String? = nil do
    # What `noir help` prints after the verb.
    def usage_args : String
      args || actions.join(" | ")
    end
  end

  COMMANDS = [
    Command.new("scan", "SCAN", "Discover endpoints in one or more codebases", args: "[PATHS...]"),
    Command.new("trace", "QUERY", "Map a request to its route, guards, params and sinks", args: "\"<METHOD> <URL>\" [PATHS...]"),
    Command.new("reach", "QUERY", "List the endpoints that touch a source file", args: "<FILE[:LINE]> [PATHS...]"),
    Command.new("query", "QUERY", "Search the attack surface with AND-ed filters", args: "[FILTERS] [PATHS...]"),
    Command.new("check", "QUERY", "Check API routes against a YAML policy", args: "--policy FILE [PATHS...]"),
    Command.new("compare", "QUERY", "Compare HTTP requests with an OpenAPI document", args: "PATH --spec FILE"),
    Command.new("diff", "QUERY", "Compare two saved JSON reports without scanning", args: "BEFORE.json AFTER.json"),
    Command.new("tui", "QUERY", "Open a saved JSON report in the terminal", args: "--from FILE"),
    Command.new("list", "MANAGEMENT", "Enumerate built-in catalogs", LIST_SUBJECTS),
    Command.new("cache", "MANAGEMENT", "Manage the on-disk LLM response cache", CACHE_ACTIONS),
    Command.new("doctor", "MANAGEMENT", "Check the local Noir setup without making changes", args: "[--help]"),
    Command.new("config", "MANAGEMENT", "Manage the user-level YAML configuration", CONFIG_ACTIONS),
    Command.new("rules", "MANAGEMENT", "Manage the passive-scan rules repository", RULES_ACTIONS),
    Command.new("completion", "UTILITY", "Generate a shell completion script", SHELLS),
    Command.new("version", "UTILITY", "Print version (or full build details)", args: "[--verbose]"),
    Command.new("explain", "UTILITY", "Explain a flag or topic with an example", EXPLAIN_TOPICS, args: "<topic>"),
    Command.new("help", "UTILITY", "Show this overview or a command's help", args: "[command]"),
  ]

  NAMES = COMMANDS.map(&.name)

  # Verbs whose next word is a path or a scan flag rather than a fixed
  # vocabulary: `scan` and the query verbs that ride its parser.
  SCAN_LIKE = %w[scan trace reach query]

  # The verb → next-word vocabulary pairs a completion script needs, in the
  # order its `case` should test them. `SCAN_LIKE` verbs are excluded: scan
  # is the fallback branch every shell falls through to, and the query verbs
  # take its flags and paths too.
  #
  # `help` completes the verb list itself, which is why this can't simply be
  # `Command#actions`.
  def self.completable : Array(Tuple(String, Array(String)))
    COMMANDS.reject { |command| SCAN_LIKE.includes?(command.name) }.map do |command|
      {command.name, command.name == "help" ? NAMES : command.actions}
    end
  end
end
