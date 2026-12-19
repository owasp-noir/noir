require "option_parser"

verbose = false
name = ""
OptionParser.parse do |parser|
  parser.on("-v", "--verbose", "Verbose output") { verbose = true }
  parser.on("-n NAME", "--name=NAME", "Name") { |n| name = n }
end

token = ENV["API_TOKEN"]
first = ARGV[0]
puts "#{verbose} #{name} #{token} #{first}"

CLI_DOCS = <<-examples
parser.on("--example", "Documentation only")
ENV["DOC_TOKEN"]
examples

WEB_DOC         = "Kemal router example"
ENV_DOC         = "ENV[\"GHOST_TOKEN\"]"
OPTION_DOC      = "parser.on(\"--ghost\")"
COMMAND_DOC     = "register_sub_command help"
DECLARATION_DOC = "define_flag ghost; define_argument spare"
