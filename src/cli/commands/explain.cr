require "../common"
require "../catalog"

module Noir::CLI::ExplainCommand
  def self.run(argv : Array(String))
    return print_help if argv.empty? || argv.includes?("-h") || argv.includes?("--help")
    Noir::CLI.die("Expected one topic. Run `noir explain --help`.") unless argv.size == 1

    topic = argv.first
    if text = explanation(topic)
      Noir::CLI::HelpText.print(STDOUT, text)
    else
      Noir::CLI.die("Unknown topic '#{topic}'. Choose from #{Catalog::EXPLAIN_TOPICS.join(", ")}.#{Noir::CLI.suggestion(topic, Catalog::EXPLAIN_TOPICS)}")
    end
  end

  def self.explanation(topic : String) : String?
    case topic
    when "--format", "-f"
      <<-TEXT
        --format (-f) selects the output format. Use `noir list formats` to see the choices.
        Example: noir scan . --format json
        TEXT
    when "config"
      <<-TEXT
        Noir reads config.yaml from its configuration directory. NOIR_HOME overrides
        the default directory. Use --config-file PATH to select another file.
        YAML overrides built-in defaults. CLI flags take precedence.
        For concurrency, a positive NOIR_CONCURRENCY overrides the YAML value.
        An explicit --concurrency overrides both.
        Example: noir config path
        TEXT
    when "exit-codes"
      <<-TEXT
        scan: 0 success, 1 error, 2 incomplete results with --strict,
              3 a change matched --fail-on.
        trace, reach, query: 0 match, 1 no match, 2 usage or report error.
        When scanning source, 1 can also mean scan validation failed (for example,
        a missing base path). Check stderr before treating 1 as no match.
        With query --fail-on-match: 3 match, 0 no match.
        check: 0 clean or warnings only, 1 scan validation error,
               2 invalid policy, usage error or incomplete evidence,
               3 error-level violation (even with incomplete evidence).
        Example: noir scan . --strict
        In a POSIX shell, run `echo $?` immediately afterwards to see the exit code.
        TEXT
    end
  end

  def self.print_help(io : IO = STDOUT)
    Noir::CLI::HelpText.print(io, <<-HELP)
      #{Noir::CLI.section("USAGE:")}
        noir explain <topic>

      #{Noir::CLI.section("TOPICS:")}
        #{Catalog::EXPLAIN_TOPICS.join(" | ")}

      #{Noir::CLI.section("EXAMPLE:")}
        noir explain --format
      HELP
  end
end
