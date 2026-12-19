require "option_parser"
require "../common"
require "../catalog"
require "../../config_initializer"
require "../../diff_gate"
require "../../models/saved_report"
require "../../output_builder/diff"
require "../../tagger/tagger"
require "../../utils/control_chars"

# `noir diff BEFORE.json AFTER.json`
#
# The diff `noir scan --diff-path` prints, computed from two saved
# `noir scan -f json` reports instead of two scans. Neither source tree, a
# git checkout nor the analyzers are needed, so a CI job can compare the
# reports it archived for two releases.
module Noir::CLI::DiffCommand
  AUTH_TAGGERS = NoirTaggers::AUTH_ENTRIES.map(&.key).to_set

  def self.run(argv : Array(String))
    args = argv.dup
    format = "plain"
    output = ""
    fail_on = [] of String
    strict = false
    help = false
    OptionParser.parse(args) do |parser|
      parser.on("-h", "--help", "Show help") { help = true }
      parser.on("-f FORMAT", "--format FORMAT", "Report format") { |value| format = value.lchop('=') }
      parser.on("-o PATH", "--output PATH", "Write the report to a file") { |value| output = value }
      parser.on("--fail-on LIST", "Exit 3 on these diff findings") { |value| fail_on.concat(Noir::DiffGate.parse(value)) }
      parser.on("--strict", "Exit 2 unless both scans were complete") { strict = true }
      # Accepted so a `noir scan ... --no-log` line can become a `noir diff`
      # line unchanged. There is no progress log to silence; the warnings
      # below are about the result, as scan's diff-format notice is.
      parser.on("--no-log", "No effect") { }
    end
    return print_help if help

    unless OutputBuilderDiff::FORMATS.includes?(format)
      Noir::CLI.die("noir diff: unknown format #{format.inspect}. Supported: #{OutputBuilderDiff::FORMATS.join(", ")}")
    end
    fail_on.uniq!
    unknown = Noir::DiffGate.unknown(fail_on)
    unless unknown.empty?
      Noir::CLI.die("noir diff: unknown --fail-on #{unknown.join(", ")}. Valid: #{Noir::DiffGate::CATEGORIES.join(", ")}")
    end
    unless args.size == 2
      Noir::CLI.die("noir diff takes two reports, the baseline first: noir diff BEFORE.json AFTER.json")
    end

    before = Noir::SavedReport.load(args[0])
    after = Noir::SavedReport.load(args[1])
    warnings(before, after, fail_on).each { |line| STDERR.puts line.colorize(:yellow) }

    options = ConfigInitializer.default_options
    options["color"] = YAML::Any.new(Colorize.enabled?)
    options["format"] = YAML::Any.new(format)
    options["output"] = YAML::Any.new(output)
    options["nolog"] = YAML::Any.new(true)
    builder = OutputBuilderDiff.new(options)
    builder.analyzer_failures = failures(before) + failures(after)
    result = builder.diff(after.endpoints, before.endpoints, origin: origin_match(before, after))
    builder.render(result, format)

    # The same order and codes as `noir scan --diff-*`: an incomplete input
    # is the more fundamental failure, so `--strict` wins over `--fail-on`.
    exit(2) if strict && !(before.complete? && after.complete?)
    counts = OutputBuilderDiff.gate_counts(result)
    fired = Noir::DiffGate.fired(fail_on, counts)
    unless fired.empty?
      STDERR.puts "noir: --fail-on matched: #{fired.join(", ") { |category| "#{counts[category]} #{category}" }}"
      exit(Noir::DiffGate::EXIT_CODE)
    end
  rescue ex : OptionParser::Exception | Noir::SavedReport::Invalid
    Noir::CLI.die(ControlChars.escape("noir diff: #{ex.message}"))
  end

  # Releases before v1.6 did not record `origins`, and the first ones no
  # `project` either. Matching on what one side never wrote would report every
  # route as removed and added again.
  def self.origin_match(before : Noir::SavedReport, after : Noir::SavedReport) : OutputBuilderDiff::OriginMatch
    reports = {before, after}
    origins = reports.all? { |report| report.versioned? || report.endpoints.any? { |endpoint| !endpoint.details.origins.empty? } }
    return OutputBuilderDiff::OriginMatch::Full if origins
    projects = reports.all? { |report| report.endpoints.any? { |endpoint| !endpoint.details.project.empty? } }
    projects ? OutputBuilderDiff::OriginMatch::Project : OutputBuilderDiff::OriginMatch::None
  end

  # The analyzer errors of one report, each naming the file it came from:
  # the merged `errors` list must still say which input was incomplete.
  def self.failures(report : Noir::SavedReport) : Array(AnalyzerFailure)
    report.errors.map { |failure| AnalyzerFailure.new(failure.tech, "#{report.path}: #{failure.message}") }
  end

  # What the diff cannot vouch for, given these two inputs. Pure so the
  # wording is unit-testable; `run` prints each line to stderr.
  def self.warnings(before : Noir::SavedReport, after : Noir::SavedReport, fail_on : Array(String)) : Array(String)
    lines = [] of String
    {before, after}.each do |report|
      if report.recorded_errors.nil?
        lines << "WARNING: #{report.path} does not record analyzer errors, so whether its scan was complete is unknown."
      end
      next if report.errors.empty?
      noun = report.errors.size == 1 ? "error" : "errors"
      lines << "WARNING: #{report.path} records #{report.errors.size} analyzer #{noun}, so endpoints may be missing from it:"
      report.errors.each { |failure| lines << "  #{ControlChars.escape(failure.tech)}: #{ControlChars.escape(failure.message)}" }
    end

    # A scan turns the auth taggers on when `--fail-on` needs them; a saved
    # report cannot be tagged after the fact. Without them on one side the
    # other side's guards read as added or removed, and without them on the
    # baseline the gates pass with nothing to compare.
    tag_gates = Noir::DiffGate.tagged(fail_on)
    { {before, after}, {after, before} }.each do |(report, other)|
      next if report.endpoints.empty? || auth_tagged?(report)
      next if tag_gates.empty? && !auth_tagged?(other)
      subject = tag_gates.empty? ? "auth and access changes" : "--fail-on #{tag_gates.join(", ")}"
      lines << "WARNING: #{report.path} has no tags from the auth taggers. " \
               "Unless it was saved with -T, #{subject} cannot be trusted."
    end

    if before.versioned? != after.versioned?
      old, new = before.versioned? ? {after, before} : {before, after}
      lines << "WARNING: #{old.path} has no schema_version, so an older Noir wrote it. " \
               "Fields that release did not write can show up as changes against #{new.path}."
    end
    lines
  end

  # Whether an auth tagger left a tag. Analyzers write tags of their own,
  # some of them `auth`, so the tag's author says it and its name does not.
  private def self.auth_tagged?(report : Noir::SavedReport) : Bool
    report.endpoints.any? { |endpoint| endpoint.tags.any? { |tag| AUTH_TAGGERS.includes?(tag.tagger) } }
  end

  def self.print_help(io : IO = STDOUT)
    Noir::CLI::HelpText.print(io, <<-HELP)
      #{Noir::CLI.section("USAGE:")}
        noir diff BEFORE.json AFTER.json [flags]

      Compare two saved `noir scan -f json` reports without scanning again.
      BEFORE is the baseline. The report is the one `noir scan --diff-path` prints.

      #{Noir::CLI.section("OPTIONS:")}
        -f, --format FORMAT    plain (default), json, yaml, toml, markdown-table or sarif
        -o, --output PATH      Also write the report to a file
        --fail-on LIST         Exit 3 on these findings: #{Noir::DiffGate::CATEGORIES.join(", ")}
        --strict               Exit 2 unless both reports record a complete scan

      #{Noir::CLI.section("EXAMPLES:")}
        noir diff v1.json v2.json
        noir diff main.json pr.json --fail-on removed,breaking -f markdown-table

      #{Noir::CLI.section("EXIT CODES:")}
        0 compared, 1 usage error or unreadable report,
        2 --strict and a report has analyzer errors or does not record them,
        3 --fail-on matched (2 takes precedence)
      HELP
  end
end
