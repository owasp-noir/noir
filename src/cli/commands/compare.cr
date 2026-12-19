require "option_parser"
require "./scan"
require "../../compare/inputs"
require "../../compare/report"

module Noir::CLI::CompareCommand
  def self.run(argv : Array(String))
    args = argv.dup
    format = "text"
    spec = nil
    help = false
    OptionParser.parse(args) do |parser|
      parser.on("-h", "--help", "Show help") { help = true }
      parser.on("--spec FILE", "OpenAPI document") do |path|
        raise Compare::InvalidInput.new("pass --spec only once") if spec
        spec = path
      end
      parser.on("-f FORMAT", "--format FORMAT", "Report format") { |value| format = value.lchop('=') }
      parser.on("--no-log", "Suppress logs") { }
    end
    return print_help if help
    unless Catalog::COMPARE_FORMATS.includes?(format)
      raise Compare::InvalidInput.new("expected text or json, got #{format.inspect}")
    end
    path = spec
    raise Compare::InvalidInput.new("--spec FILE is required") if path.nil? || path.blank?
    raise Compare::InvalidInput.new("expected one source path") unless args.size == 1
    options = Compare::Inputs.options(args.first)
    ScanCommand.prepare!(options, argv)
    contract = Compare::Inputs.document(path)
    code = Compare::Inputs.implementation(options)
    Compare::Report.new(code, contract).write(STDOUT, format)
  rescue ex : OptionParser::Exception | Compare::InvalidInput
    Noir::CLI.die(ControlChars.escape("noir compare: #{ex.message}"), 2)
  end

  def self.print_help(io : IO = STDOUT)
    Noir::CLI::HelpText.print(io, <<-HELP)
      #{Noir::CLI.section("USAGE:")}
        noir compare PATH --spec FILE [-f text|json]

      Compare implemented HTTP requests with one local OpenAPI document.
      Ambiguous routes and unknown field constraints are reported separately.

      #{Noir::CLI.section("OPTIONS:")}
        --spec FILE            OpenAPI 3.x or Swagger 2.0, YAML or JSON
        -f, --format FORMAT    text (default) or json

      #{Noir::CLI.section("EXAMPLES:")}
        noir compare ./src --spec openapi.yaml
        noir compare . --spec api.json -f json

      #{Noir::CLI.section("EXIT CODES:")}
        0 report produced, 1 invalid scan path, 2 input or analysis error
      HELP
  end
end
