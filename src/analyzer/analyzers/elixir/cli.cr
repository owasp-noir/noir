require "../../../miniparsers/elixir_source_index"
require "../../../models/analyzer"
require "../../engines/cli_endpoint_support"

module Analyzer::Elixir
  # Surfaces the command-line attack surface of Elixir programs as `cli://`
  # endpoints: stdlib OptionParser (switches), System.argv and System.get_env.
  # Line-scan; one root endpoint per binary (stdlib OptionParser has no
  # subcommands), params flag/argument/env, merged by URL.
  class Cli < Analyzer
    analyzer_for "elixir_cli"

    include CliEndpointSupport

    def analyze
      endpoints = {} of String => Endpoint
      files = get_files_by_extension(".ex") + get_files_by_extension(".exs")

      files.each do |path|
        next if file_role(path, Noir::FileRole::CLI_TEST).test?
        begin
          content = read_file_content(path)
          # Cheap reject before the full MARKERS regex: every alternative
          # contains one of these literals.
          next unless content.includes?("OptionParser") ||
                      content.includes?("System.argv") ||
                      content.includes?("Optimus")
          syntax = Noir::ElixirSourceIndex.parse(content)
          next unless syntax.calls.any? { |call| call.target.in?("OptionParser.parse", "OptionParser.parse!", "OptionParser.next", "System.argv", "Optimus.new", "Optimus.new!") }
          root_url = "cli://#{cli_binary_name(path)}"
          web = syntax.calls.any? { |call| call.target.in?("use", "import") && call.value(0).to_s.partition('.').first.in?("Phoenix", "Plug", "Bandit") }
          syntax.calls.each do |call|
            if switches = call.options["switches"]?
              switches.keys.each do |key|
                fetch_endpoint(endpoints, root_url, path, call.row + 1).push_param(Param.new(key, "", "flag"))
              end
            end
            next if web || !call.target.in?("System.get_env", "System.fetch_env", "System.fetch_env!")
            key = call.literal(0) || next
            fetch_endpoint(endpoints, root_url, path, call.row + 1).push_param(Param.new(key, "", "env"))
          end
        rescue e
          logger.debug "Error analyzing #{path}: #{e}"
          next
        end
      end
      @result.concat(cli_endpoints(endpoints))
      @result
    end

    private def cli_binary_name(path : String) : String
      stem = File.basename(path, File.extname(path))
      if stem == "main" || stem == "cli" || stem == "app"
        if name = cli_directory_binary_name(path)
          return name
        end
      end
      stem
    end
  end
end
