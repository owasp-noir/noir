require "./startup"
require "./commands/list"
require "./commands/diff"

module Noir::CLI::Router
  # A saved-report diff needs the tagger registry but not the scan engine.
  # Keep the list command's requires here so the standalone catalog printers
  # only initialize the metadata they access during Router.prepare.
  def self.run_diff_command(command : String, args : Array(String)) : Bool
    return false unless command == "diff"
    DiffCommand.run(strip_global_flags(args))
    true
  rescue ex : IO::Error
    handle_io_error(ex)
  end
end
