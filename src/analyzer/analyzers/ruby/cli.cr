require "../../engines/ruby_engine"
require "../../engines/cli_endpoint_support"
require "../../../miniparsers/ruby_cli_extractor"

module Analyzer::Ruby
  class Cli < RubyEngine
    analyzer_for "ruby_cli"
    include CliEndpointSupport

    def analyze
      endpoints = {} of String => Endpoint
      get_files_by_extension(".rb").each do |path|
        next unless base_paths.any? { |base| path_under_root?(path, base) }
        next if RubyEngine.ruby_test_path?(path)
        begin
          program = Noir::RubyCliExtractor.extract(read_file_content(path)) || next
          root = "cli://#{program.name || ruby_binary_name(path)}"
          program.inputs.each do |input|
            url = input.command.empty? ? root : "#{root}/#{input.command}"
            endpoint = fetch_endpoint(endpoints, url, path, input.line)
            endpoint.push_param(Param.new(input.name, "", input.type)) unless input.name.empty?
          end
        rescue e
          logger.debug "Error analyzing #{path}: #{e}"
        end
      end
      @result.concat(cli_endpoints(endpoints))
      Fiber.yield
      @result
    end

    private def ruby_binary_name(path : String) : String
      stem = File.basename(path, ".rb")
      stem.in?("main", "cli", "app") ? (cli_directory_binary_name(path) || stem) : stem
    end
  end
end
