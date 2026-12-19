require "../../../models/analyzer"
require "../../../miniparsers/dart_comments"
require "../../engines/cli_endpoint_support"

module Analyzer::Dart
  # Surfaces the command-line attack surface of Dart programs as `cli://`
  # endpoints: the args package (ArgParser / CommandRunner) plus
  # main(List<String>) argv and Platform.environment. Line-scan, merged by URL.
  class Cli < Analyzer
    analyzer_for "dart_cli"

    include CliEndpointSupport

    ARGPARSER_VAR  = /(\w+)\s*=\s*ArgParser\s*\(/
    SUBCOMMAND_VAR = /(\w+)\s*=\s*\w+\s*\.\s*addCommand\s*\(\s*['"]([^'"]+)['"]/
    ADD_COMMAND    = /\.addCommand\s*\(\s*['"]([^'"]+)['"]/
    ADD_OPTION     = /(\w+)\s*\.\s*addOption\s*\(\s*['"]([^'"]+)['"]/
    ADD_FLAG       = /(\w+)\s*\.\s*addFlag\s*\(\s*['"]([^'"]+)['"]/
    RUNNER_NAME    = /\bget\s+name\s*=>\s*['"]([^'"]+)['"]/
    ARGS_IDX       = /\bargs\s*\[\s*(\d+)\s*\]/
    PLATFORM_ENV   = /Platform\.environment\s*\[\s*['"]([^'"]+)['"]\s*\]/

    CLI_IMPORT_RE = /^\s*(import)\s+['"]package:(?:args|dcli)\//m
    WEB_IMPORT_RE = /^\s*(import)\s+['"]package:(?:shelf|dart_frog|angel3|alfred)\//m
    CODE_MARKERS  = /\bArgParser\s*\(|\bCommandRunner\b|\bextends\s+Command\b|main\s*\(\s*List<String>/
    WEB_CODE      = /\bHttpServer\.bind\b/

    def analyze
      endpoints = {} of String => Endpoint
      get_files_by_extension(".dart").each do |path|
        next if file_role(path, Noir::FileRole::CLI_TEST).test?
        next unless File.exists?(path)
        begin
          content = read_file_content(path)
          cleaned = Noir::DartComments.strip(content)
          code = Noir::DartComments.strip(cleaned, mask_literals: true)
          next unless cli_file?(cleaned, code)
          root_url = "cli://#{cli_binary_name(path)}"
          emit_env = !web_file?(cleaned, code)
          scan(cleaned.lines, code.lines, path, root_url, endpoints, emit_env)
        rescue e
          logger.debug "Error analyzing #{path}: #{e}"
          next
        end
      end
      @result.concat(cli_endpoints(endpoints))
      @result
    end

    private def cli_file?(cleaned : String, code : String) : Bool
      return true if code.matches?(CODE_MARKERS)

      source_chars = cleaned.chars
      code_chars = code.chars
      cleaned.scan(CLI_IMPORT_RE) do |match|
        return true if Noir::DartComments.code_at?(source_chars, code_chars, match.begin(1))
      end
      false
    end

    private def web_file?(cleaned : String, code : String) : Bool
      return true if code.matches?(WEB_CODE)

      source_chars = cleaned.chars
      code_chars = code.chars
      cleaned.scan(WEB_IMPORT_RE) do |match|
        return true if Noir::DartComments.code_at?(source_chars, code_chars, match.begin(1))
      end
      false
    end

    private def scan(lines, code_lines, path, root_url, endpoints, emit_env)
      current_url = root_url            # cursor for CommandRunner `get name`
      var_urls = {} of String => String # ArgParser / addCommand variables
      lines.each_with_index do |line, index|
        code_line = code_lines[index]? || line
        source_chars = line.chars
        code_chars = code_line.chars
        line_no = index + 1

        if m = line.match(ARGPARSER_VAR)
          var_urls[m[1]] = root_url if Noir::DartComments.code_at?(source_chars, code_chars, m.begin(1))
        end
        if m = line.match(SUBCOMMAND_VAR)
          next unless Noir::DartComments.code_at?(source_chars, code_chars, m.begin(1))

          url = "#{root_url}/#{m[2]}"
          var_urls[m[1]] = url
          current_url = url
          fetch_endpoint(endpoints, url, path, line_no)
        elsif m = line.match(ADD_COMMAND)
          next unless Noir::DartComments.code_at?(source_chars, code_chars, m.begin(0))

          current_url = "#{root_url}/#{m[1]}"
          fetch_endpoint(endpoints, current_url, path, line_no)
        end
        if m = line.match(RUNNER_NAME)
          next unless Noir::DartComments.code_at?(source_chars, code_chars, m.begin(0))

          current_url = "#{root_url}/#{m[1]}"
          fetch_endpoint(endpoints, current_url, path, line_no)
        end
        # Options/flags attribute by receiver variable (root parser vs a
        # subcommand var); CommandRunner's `argParser.addOption` falls back to
        # the current `get name` cursor.
        if m = line.match(ADD_OPTION)
          next unless Noir::DartComments.code_at?(source_chars, code_chars, m.begin(1))

          fetch_endpoint(endpoints, var_urls[m[1]]? || current_url, path, line_no).push_param(Param.new(m[2], "", "flag"))
        end
        if m = line.match(ADD_FLAG)
          next unless Noir::DartComments.code_at?(source_chars, code_chars, m.begin(1))

          fetch_endpoint(endpoints, var_urls[m[1]]? || current_url, path, line_no).push_param(Param.new(m[2], "", "flag"))
        end
        if m = line.match(ARGS_IDX)
          next unless Noir::DartComments.code_at?(source_chars, code_chars, m.begin(0))

          fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new("arg#{m[1]}", "", "argument"))
        end
        if emit_env
          line.scan(PLATFORM_ENV) do |em|
            next unless Noir::DartComments.code_at?(source_chars, code_chars, em.begin(0))

            fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new(em[1], "", "env"))
          end
        end
      end
    end

    private def cli_binary_name(path : String) : String
      stem = File.basename(path, ".dart")
      if stem == "main" || stem == "cli" || stem == "app"
        if name = cli_directory_binary_name(path)
          return name
        end
      end
      stem
    end
  end
end
