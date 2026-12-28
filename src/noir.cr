require "option_parser"
require "colorize"

module Noir
  VERSION = "1.6.0"
end

require "./cli/startup"

# Crystal 1.22 makes STDOUT/STDERR `exit 141` on a broken pipe before any
# rescue runs. Keep handling it ourselves so `noir ... | head` still exits 0
# (see `Router.prepare` and `NoirLogger.broken_pipe?`).
{% if IO::FileDescriptor.has_method?("exit_on_broken_pipe=") %}
  STDOUT.exit_on_broken_pipe = false
  STDERR.exit_on_broken_pipe = false
{% end %}

# Crystal runs top-level initializers in require order. Keep the engine
# below this point so standalone commands skip its registries and regexes.
pending = Noir::CLI::Router.prepare(ARGV)
exit unless pending

require "./cli/catalog_commands"
exit if Noir::CLI::Router.run_catalog_command(*pending)

require "./cli/router"
require "./ext/macos_ca"

Noir::CLI::Router.run(*pending)
