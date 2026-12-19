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
  # Line-scan analyzer (Go/Ruby/Rust CLI house style) merging endpoints by
  # URL. Subclasses Analyzer directly (SwiftEngine#analyze_file is abstract)
  # and reuses SwiftEngine.swift_test_path? to skip tests.
  class Cli < Analyzer
    analyzer_for "swift_cli"

    include CliEndpointSupport

    PARSABLE_STRUCT  = /\b(?:struct|enum|class)\s+(\w+)\s*:\s*[^\{]*\b(?:Async)?ParsableCommand\b/
    COMMAND_NAME     = /\bcommandName\s*:\s*"([^"]+)"/
    COMMAND_NAME_KEY = /\bcommandName\s*:/
    SUBCOMMANDS_KEY  = /\bsubcommands:/
    OPTION_FLAG      = /@(?:Option|Flag)\b/
    ARGUMENT_WRAP    = /@Argument\b/
    # `name: .customLong("x")` or the first one in `name: [.short, .customLong("x")]`.
    CUSTOM_LONG      = /name:\s*(?:\[[^\]]*?)?\.(?:customLong|long)\s*\(\s*"([^"]+)"/
    CUSTOM_LONG_CALL = /\.(?:customLong|long)\s*\(/
    VAR_DECL         = /\bvar\s+(\w+)/

    GETENV   = /\bgetenv\s*\(\s*"([^"]+)"/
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
          lines = content.lines
          code_lines = lexer.code_lines
          masked_lines = lexer.masked_lines
          masked = lexer.masked_source
          next unless cli_evidence?(masked)

          binary = swift_binary_name(masked_lines, code_lines, path)
          root_url = "cli://#{binary}"
          emit_env = !masked.matches?(WEB_FRAMEWORK_RE)
          scan(lines, code_lines, masked_lines, path, binary, root_url, endpoints, emit_env)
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
    private def swift_binary_name(masked_lines : Array(String), code_lines : Array(String), path : String) : String
      fallback : String? = nil
      masked_lines.each_with_index do |line, i|
        next unless sm = line.match(PARSABLE_STRUCT)
        name = command_name_after(code_lines, masked_lines, i) || sm[1].downcase
        # The first ParsableCommand is the binary unless a later one is the
        # explicit root (declares `subcommands:`).
        fallback ||= name
        (i...Math.min(i + 20, masked_lines.size)).each do |j|
          return name if masked_lines[j].matches?(SUBCOMMANDS_KEY)
        end
      end
      fallback || File.basename(path, ".swift")
    end

    # commandName from a CommandConfiguration that may open a few lines below
    # the struct declaration.
    private def command_name_after(lines : Array(String), masked_lines : Array(String), start : Int32) : String?
      (start...Math.min(start + 15, lines.size)).each do |j|
        masked_line = masked_lines[j]?
        next unless masked_line
        next unless key = masked_line.match(COMMAND_NAME_KEY)
        key_start = key.begin(0) || 0

        lines[j].scan(COMMAND_NAME) do |match|
          return match[1] if match.begin(0) == key_start
        end
      end
      nil
    end

    private def scan(lines : Array(String), code_lines : Array(String), masked_lines : Array(String), path : String, binary : String,
                     root_url : String, endpoints : Hash(String, Endpoint), emit_env : Bool)
      current_url = root_url
      pending : Symbol? = nil # :flag | :argument awaiting the var name
      pending_custom : String? = nil
      lines.each_with_index do |line, index|
        line_no = index + 1
        code = code_lines[index]? || line
        masked = masked_lines[index]? || line

        if sm = masked.match(PARSABLE_STRUCT)
          # Unnamed, the binary keeps its lowercased type name; a subcommand
          # takes ArgumentParser's default, the kebab-cased type name.
          explicit = command_name_after(code_lines, masked_lines, index)
          current_url = (explicit || sm[1].downcase) == binary ? root_url : "#{root_url}/#{explicit || camel_to_kebab(sm[1])}"
          fetch_endpoint(endpoints, current_url, path, line_no)
        end

        if masked.matches?(OPTION_FLAG)
          pending = :flag
          pending_custom = nil
        elsif masked.matches?(ARGUMENT_WRAP)
          pending = :argument
          pending_custom = nil
        end

        if pending == :flag && masked.matches?(CUSTOM_LONG_CALL)
          pending_custom ||= code.match(CUSTOM_LONG).try(&.[1])
        end

        if pending && (vm = masked.match(VAR_DECL))
          name = pending_custom || camel_to_kebab(vm[1])
          type = pending == :flag ? "flag" : "argument"
          fetch_endpoint(endpoints, current_url, path, line_no).push_param(Param.new(name, "", type))
          pending = nil
          pending_custom = nil
        end

        if emit_env
          code.scan(PROC_ENV) do |em|
            receiver = em[0].split('[').first.rstrip
            next unless call_in_code?(code, masked, em, receiver)
            fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new(em[1], "", "env"))
          end
          code.scan(GETENV) do |em|
            receiver = em[0].split('(').first.rstrip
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
