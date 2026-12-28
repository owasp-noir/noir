require "./startup"
require "./commands/list"
require "./commands/diff"

module Noir::CLI::Router
  # Both commands use the tagger registry. A saved-report diff and the
  # built-in catalogs can run without initializing detectors and analyzers.
  def self.run_catalog_command(command : String, args : Array(String)) : Bool
    case command
    when "list" then ListCommand.run(strip_global_flags(args))
    when "diff" then DiffCommand.run(strip_global_flags(args))
    else             return false
    end
    true
  rescue ex : IO::Error
    handle_io_error(ex)
  end
end
