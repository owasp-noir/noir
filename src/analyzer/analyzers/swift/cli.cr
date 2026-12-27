require "../../../miniparsers/swift_command_extractor"
require "../../../models/analyzer"
require "../../engines/swift_engine"
require "../../engines/cli_endpoint_support"

module Analyzer::Swift
  # Surfaces the command-line attack surface of Swift programs as `cli://`
  # endpoints: one endpoint per (sub)command with named options
  # (param_type "flag"), positional arguments ("argument") and consumed
  # environment variables ("env"). Covers swift-argument-parser plus builtin
  # CommandLine.arguments / ProcessInfo.environment / getenv.
  #
  class Cli < Analyzer
    analyzer_for "swift_cli"

    include CliEndpointSupport

    EVIDENCE         = /\bimport\s+ArgumentParser\b|\b(?:Async)?ParsableCommand\b|@(?:ArgumentParser\.)?(?:Option|Flag|Argument)\b|\bCommandLine\s*\.\s*arguments\b/
    WEB_FRAMEWORK_RE = /\bimport\s+(?:Vapor|Hummingbird\w*|Kitura\w*)\b|\bapp\.environment\b/

    def analyze
      endpoints = {} of String => Endpoint

      get_files_by_extension(".swift").each do |path|
        relative = base_relative_path(path)
        next if SwiftEngine.swift_test_path?(relative) || SwiftEngine.swift_vendor_path?(relative)

        begin
          content = read_file_content(path)
          lexer = Noir::SwiftLexer.for(content)
          next unless lexer.syntax_source.matches?(EVIDENCE)
          index = Noir::SwiftSourceIndex.for(content)
          scan(index, path, endpoints, !lexer.syntax_source.matches?(WEB_FRAMEWORK_RE))
        rescue e
          logger.debug "Error analyzing #{path}: #{e}"
          next
        end
      end

      @result.concat(cli_endpoints(endpoints))
      @result
    end

    private def scan(index : Noir::SwiftSourceIndex, path : String, endpoints : Hash(String, Endpoint), emit_env : Bool)
      extractor = Noir::SwiftCommandExtractor.new(index, File.basename(path, ".swift"))
      extractor.urls.each do |open, url|
        fetch_endpoint(endpoints, url, path, index.row(open) + 1)
      end
      add = ->(url : String, row : Int32, name : String, kind : String) do
        fetch_endpoint(endpoints, url, path, row + 1).push_param(Param.new(name, "", kind))
      end
      extractor.each_option(&add)
      extractor.each_environment(&add) if emit_env
      extractor.each_subscript(emit_env, &add)
    end
  end
end
