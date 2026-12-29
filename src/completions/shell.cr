require "../cli/catalog"
require "../cli/scan_flags"

# Helpers shared by the four completion-script generators.
module Noir::Completions
  # Wraps `value` in a single-quoted shell literal, closing and reopening the
  # quote around any `'` it contains. zsh, bash and fish all read `'\''` as
  # an embedded quote, so one form covers every script we emit — which
  # matters because the strings being quoted are command summaries and flag
  # descriptions written by contributors, not constants chosen for this.
  def self.quote(value : String) : String
    "'#{value.gsub("'", %q('\''))}'"
  end

  alias Flag = Noir::CLI::ScanFlags::Flag
  alias Arg = Noir::CLI::ScanFlags::Arg

  # The small commands accept global switches and their own options only.
  # Reuse the existing flag metadata wherever the spelling and values agree.
  COMMON = Noir::CLI::ScanFlags::FLAGS.select do |flag|
    flag.long == "--help" || Noir::CLI::Catalog::GLOBAL_FLAGS.includes?(flag.long)
  end

  def self.flags_for(command : String) : Array(Flag)
    extra = case command
            when "compare"
              [Flag.new("--spec", "OpenAPI document", Arg::File, hint: "path"),
               format_flag(Noir::CLI::Catalog::COMPARE_FORMATS), scan_flag("--no-log")]
            when "check"
              [Flag.new("--policy", "YAML policy file", Arg::File, hint: "path"),
               format_flag(Noir::CLI::Catalog::CHECK_FORMATS),
               scan_flag("--only-techs"), scan_flag("--exclude-techs"), scan_flag("--exclude-path"), scan_flag("--no-log")]
            when "diff"
              [format_flag(Noir::CLI::Catalog::DIFF_FORMATS), scan_flag("--output"), scan_flag("--fail-on"),
               Flag.new("--strict", "Exit 2 unless both reports record a complete scan"), scan_flag("--no-log")]
            when "tui"
              [Flag.new("--from", "Saved JSON report", Arg::File, hint: "path")]
            when "list"
              [format_flag(Noir::CLI::Catalog::LIST_FORMATS), scan_flag("--tagger-rules")]
            when "config"
              [scan_flag("--config-file")]
            when "rules"
              [Flag.new("--verbose", "Show progress", shorts: %w[-v]), Flag.new("--debug", "Show diagnostics")]
            when "version"
              [Flag.new("--verbose", "Show build details")]
            else
              return COMMON.dup
            end
    COMMON + extra
  end

  def self.format_flag(choices : Array(String)) : Flag
    Flag.new("--format", "Output format", Arg::Choice, %w[-f], "format", choices)
  end

  private def self.scan_flag(name : String) : Flag
    Noir::CLI::ScanFlags::FLAGS.find! { |flag| flag.long == name }
  end

  # Bash and Fish need both the per-command flags and the set of options
  # that consume a value. Build the table once per script, on demand.
  record Command, name : String, actions : Array(String), flags : Array(Flag)

  def self.commands : Array(Command)
    Noir::CLI::Catalog.completable.map do |(name, actions)|
      Command.new(name, actions, flags_for(name))
    end
  end

  def self.action_value_flags(commands : Array(Command)) : Array(String)
    names = [] of String
    commands.each do |command|
      command.flags.each do |flag|
        next unless flag.takes_value?
        names.concat(flag.shorts) << flag.long
      end
    end
    names.uniq!
  end

  INSPECT_COMMANDS = Noir::CLI::Catalog::SCAN_LIKE - ["scan"]
end
