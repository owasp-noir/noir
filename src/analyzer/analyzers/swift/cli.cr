require "../../../miniparsers/swift_source_index"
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

    PARSABLE_STRUCT = /\b(?:struct|enum|class)\s+(\w+)\s*:\s*[^\{]*\b(?:Async)?ParsableCommand\b/
    OPTION_FLAG     = /@(?:Option|Flag)\b/
    ARGUMENT_WRAP   = /@Argument\b/
    # `name: .customLong("x")` or the first one in `name: [.short, .customLong("x")]`.
    PROC_ENV = /ProcessInfo(?:\.processInfo|\(\))?\.environment\s*\[\s*"([^"]+)"\s*\]/
    ARGS_IDX = /\bCommandLine\.arguments\s*\[\s*(\d+)\s*\]/

    WEB_FRAMEWORK_RE = /\bimport\s+(?:Vapor|Hummingbird\w*|Kitura\w*)\b|\bapp\.environment\b/

    def analyze
      endpoints = {} of String => Endpoint

      get_files_by_extension(".swift").each do |path|
        next if SwiftEngine.swift_test_path?(base_relative_path(path))
        next unless File.exists?(path)

        begin
          content = read_file_content(path)
          lexer = Noir::SwiftLexer.for(content)
          next unless cli_evidence?(lexer.masked_source)
          index = Noir::SwiftSourceIndex.new(content)
          scan(index, path, endpoints, !lexer.masked_source.matches?(WEB_FRAMEWORK_RE))
        rescue e
          logger.debug "Error analyzing #{path}: #{e}"
          next
        end
      end

      @result.concat(cli_endpoints(endpoints))
      @result
    end

    private def cli_evidence?(masked : String) : Bool
      masked.includes?("import ArgumentParser") || masked.matches?(PARSABLE_STRUCT) ||
        masked.matches?(OPTION_FLAG) || masked.matches?(ARGUMENT_WRAP) ||
        masked.matches?(/\bCommandLine\.arguments\b/)
    end

    # The root command is the ParsableCommand whose configuration declares
    # `subcommands:`; its commandName (or struct name) is the binary.
    private def scan(index : Noir::SwiftSourceIndex, path : String, endpoints : Hash(String, Endpoint), emit_env : Bool)
      configs = index.calls.select(&.name.==("CommandConfiguration")).index_by(&.scope)
      commands = {} of Int32 => String
      root = nil
      index.types.each do |open, type|
        next unless index.header(open).matches?(PARSABLE_STRUCT)
        config = configs[open]?
        explicit = config.try(&.argument("commandName")).try(&.strip('"'))
        commands[open] = explicit || camel_to_kebab(type)
        root ||= open if config.try(&.argument("subcommands"))
      end
      root ||= commands.keys.first?
      binary = root ? configs[root]?.try(&.argument("commandName")).try(&.strip('"')) || index.types[root].downcase : File.basename(path, ".swift")
      root_url = "cli://#{binary}"
      urls = {} of Int32 => String
      commands.each do |open, command|
        url = urls[open] = open == root ? root_url : "#{root_url}/#{command}"
        fetch_endpoint(endpoints, url, path, index.row(open) + 1)
      end
      index.properties.each do |property|
        next unless property.wrapper.in?("Option", "Flag", "Argument")
        kind = property.wrapper == "Argument" ? "argument" : "flag"
        custom = Noir::SwiftSourceIndex.new(property.arguments).calls.find(&.name.in?("customLong", "long"))
        name = custom.try(&.args.first?).try(&.literal) || camel_to_kebab(property.name)
        url = urls[property.scope]? || root_url
        fetch_endpoint(endpoints, url, path, property.row + 1).push_param(Param.new(name, "", kind))
      end

      if emit_env
        index.calls.each do |call|
          next unless call.name == "getenv"
          key = call.args.first?.try(&.literal) || next
          fetch_endpoint(endpoints, root_url, path, call.row + 1).push_param(Param.new(key, "", "env"))
        end
      end
      index.lexer.code_lines.each_with_index do |code, row|
        masked = index.lexer.masked_lines[row]? || code
        line_no = row + 1
        if emit_env
          code.scan(PROC_ENV) do |em|
            receiver = em[0].split('[').first.rstrip
            next unless call_in_code?(code, masked, em, receiver)
            fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new(em[1], "", "env"))
          end
        end
        code.scan(ARGS_IDX) do |m|
          receiver = m[0].split('[').first.rstrip
          next unless call_in_code?(code, masked, m, receiver)
          unless m[1] == "0"
            fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new("arg#{m[1]}", "", "argument"))
          end
        end
      end
    end

    private def call_in_code?(line : String, masked_line : String, match : Regex::MatchData, receiver : String) : Bool
      start = match.begin(0) || 0
      finish = start + receiver.size
      line[start...finish] == masked_line[start...finish]
    end

    # ArgumentParser's default spelling of a property or command type name:
    # `dryRun` -> `dry-run`, `orderID` -> `order-id`, `HTTPItems` -> `http-items`.
    private def camel_to_kebab(name : String) : String
      name.gsub(/([a-z0-9])([A-Z])/, "\\1-\\2").gsub(/([A-Z]+)([A-Z][a-z])/, "\\1-\\2").downcase
    end
  end
end
