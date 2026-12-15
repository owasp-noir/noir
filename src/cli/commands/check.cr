require "option_parser"
require "./config"
require "./scan"
require "../../policy/evaluator"

module Noir::CLI::CheckCommand
  def self.run(argv : Array(String))
    args = argv.dup
    format = "text"
    policy = nil
    help = false
    only = [] of String
    exclude = [] of String
    skip = [] of String
    OptionParser.parse(args) do |parser|
      parser.on("-h", "--help", "Show help") { help = true }
      parser.on("--policy FILE", "YAML policy") do |path|
        raise Policy::Invalid.new("pass --policy only once") if policy
        policy = path
      end
      parser.on("-f FORMAT", "--format FORMAT", "Report format") { |value| format = value.lchop('=') }
      parser.on("--only-techs LIST", "Limit technologies") { |value| only << value }
      parser.on("--exclude-techs LIST", "Exclude technologies") { |value| exclude << value }
      parser.on("--exclude-path GLOB", "Exclude paths") { |value| skip << value }
      parser.on("--no-log", "Suppress scan logs") { }
      parser.on("--no-color", "Disable color") { }
      parser.on("--no-spinner", "Disable spinner") { }
    end
    return print_help if help
    unless Catalog::CHECK_FORMATS.includes?(format)
      raise Policy::Invalid.new("unknown format #{format.inspect}, expected text or json")
    end
    path = policy
    raise Policy::Invalid.new("--policy FILE is required") if path.nil? || path.blank?
    rules = load_policy(path)

    # A check is a single local scan. Starting with built-in defaults keeps
    # user-level diff, delivery and output settings out of the CI job.
    options = ConfigInitializer.default_options
    options["base"] = YAML::Any.new(args.map { |base| YAML::Any.new(base) })
    options["only_techs"] = YAML::Any.new(only.join(","))
    options["exclude_techs"] = YAML::Any.new(exclude.join(","))
    options["exclude_path"] = YAML::Any.new(skip.join(","))
    options["nolog"] = YAML::Any.new(true)
    ScanCommand.prepare!(options, argv)
    unless only.empty? || exclude.empty?
      included = NoirTechs.resolve_tech_list(options["only_techs"].to_s)
      excluded = NoirTechs.resolve_tech_list(options["exclude_techs"].to_s)
      if (included - excluded).empty?
        raise Policy::Invalid.new("--exclude-techs excludes every technology selected by --only-techs")
      end
    end
    app, _ = ScanCommand.collect(options)
    report = Policy::Evaluator.evaluate(rules, app.endpoints, app.openapi_coverage, app.analyzer_failures)
    exit(emit(report, format))
  rescue ex : OptionParser::Exception | Policy::Invalid
    Noir::CLI.die(ControlChars.escape("noir check: #{ex.message}"), 2)
  end

  private def self.load_policy(path : String) : Array(Policy::Rule)
    raise Policy::Invalid.new("expected a policy file") unless File.file?(path)
    Policy::Document.parse(ConfigCommand.read_config_file(path))
  rescue ex : IO::Error | Policy::Invalid
    raise Policy::Invalid.new("#{path}: #{ex.message}")
  end

  def self.emit(report : Policy::Report, format : String, io : IO = STDOUT) : Int32
    # The router treats a broken pipe as success for display commands.
    # A CI gate must preserve its verdict even when the reader stops early.
    begin
      write_report(report, format, io)
      io.flush
    rescue ex : IO::Error
      raise ex unless NoirLogger.broken_pipe?(ex)
    end
    return 3 if report.violations.any? { |finding| finding.severity == "error" }
    report.incomplete? ? 2 : 0
  end

  private def self.write_report(report : Policy::Report, format : String, io : IO)
    if format == "json"
      report.to_json(io)
      io.puts
    else
      report.violations.each { |finding| write_finding(io, "violation", finding) }
      report.unevaluated.each { |finding| write_finding(io, "unevaluated", finding) }
      report.scan_errors.each { |error| io.puts ControlChars.escape("scan error [#{error.tech}] #{error.message}") }
      report.unmatched_rules.each { |id| io.puts "unmatched #{id} - no routes selected" }
      io.puts "violations=#{report.violations.size} unevaluated=#{report.unevaluated.size} scan_errors=#{report.scan_errors.size}"
    end
  end

  private def self.write_finding(io : IO, status : String, finding : Policy::Finding)
    location = finding.path.try { |path| finding.line ? "#{path}:#{finding.line}" : path }
    text = "#{status} [#{finding.severity}] #{finding.rule_id} #{finding.method} #{finding.url}"
    text += " (#{location})" if location
    io.puts ControlChars.escape("#{text} - #{finding.reason}")
  end

  def self.print_help(io : IO = STDOUT)
    Noir::CLI::HelpText.print(io, <<-HELP)
      #{Noir::CLI.section("USAGE:")}
        noir check --policy FILE [paths...] [flags]

      Evaluate all version 1 YAML rules in one local scan using built-in defaults.
      Each rule selects routes with match and checks them against require.
      Rules that select no routes are listed as unmatched and do not fail CI.

      #{Noir::CLI.section("OPTIONS:")}
        --policy FILE          Required YAML policy file
        -f, --format FORMAT    text (default) or json
        --only-techs LIST      Limit detection to these technologies
        --exclude-techs LIST   Skip these technologies
        --exclude-path GLOB    Skip matching files

      #{Noir::CLI.section("EXAMPLE:")}
        noir check --policy .noir-policy.yml -f json .

      #{Noir::CLI.section("EXIT CODES:")}
        0 clean or warnings only, 1 scan validation error,
        2 invalid policy, usage error or incomplete evidence,
        3 error-level violation (takes precedence over incomplete evidence)
      HELP
  end
end
