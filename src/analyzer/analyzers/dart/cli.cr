require "../../../models/analyzer"
require "./dart_helper"
require "../../engines/cli_endpoint_support"

module Analyzer::Dart
  # Surfaces the command-line attack surface of Dart programs as `cli://`
  # endpoints: the args package (ArgParser / CommandRunner) plus
  # main(List<String>) argv and Platform.environment. Merged by URL.
  class Cli < Analyzer
    analyzer_for "dart_cli"

    include CliEndpointSupport

    RUNNER_NAME  = /\bget\s+name\s*=>\s*['"]([^'"]+)['"]/
    ARGS_IDX     = /\bargs\s*\[\s*(\d+)\s*\]/
    PLATFORM_ENV = /Platform\.environment\s*\[\s*['"]([^'"]+)['"]\s*\]/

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
          index = Noir::DartSourceIndex.new(content)
          cleaned, code = index.source, index.code
          next unless cli_file?(cleaned, code)
          root_url = "cli://#{cli_binary_name(path)}"
          emit_env = !web_file?(cleaned, code)
          scan(index, path, root_url, endpoints, emit_env)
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

    private def scan(source, path, root_url, endpoints, emit_env)
      current_url = root_url
      var_urls = {} of String => String
      targets = {} of Int32 => String
      calls = source.calls.group_by { |call| source.offsets.line(call.start) }
      code_lines = source.code.lines
      source.source.lines.each_with_index do |line, index|
        code_line = code_lines[index]? || line
        source_chars = line.chars
        code_chars = code_line.chars
        line_no = index + 1
        if (m = line.match(RUNNER_NAME)) && Noir::DartComments.code_at?(source_chars, code_chars, m.begin(0))
          current_url = "#{root_url}/#{m[1]}"
          fetch_endpoint(endpoints, current_url, path, line_no)
        end
        calls[line_no]?.try &.each do |call|
          if call.name == "ArgParser"
            call.assigned.try { |name| var_urls[name] = root_url }
            targets[call.open] = root_url
            next
          end
          next unless call.name.in?("addCommand", "addOption", "addFlag") && (call.receiver || call.target)
          name = source.arguments(call).first?.try { |arg| Helper.extract_string_literal(arg) }
          next unless name
          if call.name == "addCommand"
            current_url = "#{root_url}/#{name}"
            call.assigned.try { |var| var_urls[var] = current_url }
            targets[call.open] = current_url
            fetch_endpoint(endpoints, current_url, path, line_no)
          else
            url = call.receiver.try { |var| var_urls[var]? } || call.target.try { |pos| targets[pos]? } || current_url
            fetch_endpoint(endpoints, url, path, line_no).push_param(Param.new(name, "", "flag"))
          end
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
