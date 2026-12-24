require "../../../miniparsers/csharp_calls"
require "../../../models/analyzer"
require "./common"
require "../../engines/cli_endpoint_support"

module Analyzer::CSharp
  # Surfaces the command-line attack surface of C# programs as `cli://`
  # endpoints: one endpoint per (sub)command with named options
  # (param_type "flag"), positional arguments ("argument") and consumed
  # environment variables ("env"). Covers `Main(string[] args)` /
  # GetCommandLineArgs / GetEnvironmentVariable plus System.CommandLine,
  # CommandLineParser, CliFx, Spectre.Console.Cli,
  # McMaster.Extensions.CommandLineUtils and Cocona.
  #
  # Line-scan analyzer (Go/Ruby/Rust CLI house style) merging endpoints by
  # URL. Subclasses Analyzer directly (there is no C# engine) and reuses
  # Common.csharp_test_path? to skip test files.
  class Cli < Analyzer
    analyzer_for "cs_cli"

    include Common
    include CliEndpointSupport

    # System.CommandLine (builder). Variable-mapped: a command/option binds to
    # its receiver variable, so root options declared after a subcommand
    # aren't mis-attributed to the subcommand.
    ROOT_COMMAND = /\bnew\s+RootCommand\b/
    CALLS        = %w[RootCommand Command AddCommand AddOption AddGlobalOption AddArgument Option Argument GetEnvironmentVariable]
    ATTRS        = %w[Verb Command Option CommandOption CommandParameter Argument]
    VERB_ATTR    = /\[\s*(?:Verb|Command)\s*\(\s*@?"([^"]+)"/
    MAIN_ARGS    = /\bstatic\s+(?:async\s+)?(?:int|void|Task(?:<int>)?)\s+Main\s*\(\s*string\s*\[\s*\]\s+(\w+)\s*\)/
    GET_CMD_ARGS = /\bEnvironment\.GetCommandLineArgs\s*\(/

    # Marker strings must not substring-match unrelated code: a bare
    # "CommandLine" would also hit `Environment.GetCommandLineArgs` (or any
    # comment), qualifying a web app as a framework CLI and leaking its env
    # reads. CommandLineParser is matched via its `using CommandLine` /
    # `CommandLine.Parser` namespace forms instead (same shape the cs_cli
    # detector uses). Cocona is matched via its `using Cocona` / `CoconaApp.*`
    # forms for the same reason ("Cocona" alone is specific enough as a
    # substring, but we keep the same regex shape for consistency).
    CLI_LIB_MARKERS  = /System\.CommandLine|CliFx|Spectre\.Console\.Cli|McMaster\.Extensions\.CommandLineUtils/
    CLP_NAMESPACE    = /\busing\s+CommandLine\b|\bCommandLine\.Parser\b|\bParser\.Default\.ParseArguments\b/
    COCONA_NAMESPACE = /\busing\s+Cocona\b|\bCoconaApp\.(?:Create|Run)\b/
    WEB_HOST_RE      = /\bWebApplication\.(?:Create(?:Builder|SlimBuilder|EmptyBuilder)?|CreateDefault)\b|\bnew\s+HttpListener\b|\.MapGet\s*\(|\.MapControllers\s*\(|\[\s*ApiController\s*\]|:\s*ControllerBase\b|\bHost\.CreateDefaultBuilder\b/

    def analyze
      assemblies = collect_csproj_names
      endpoints = {} of String => Endpoint

      get_files_by_extension(".cs").each do |path|
        next if Common.csharp_test_path?(base_relative_path(path))
        next unless File.exists?(path)

        begin
          content = read_file_content(path)
          next unless cli_evidence?(content)

          binary = csharp_binary_name(assemblies, path)
          root_url = "cli://#{binary}"
          framework_cli = cli_library?(content)
          emit_builtin = framework_cli || !content.matches?(WEB_HOST_RE)
          scan(Noir::CSharpLexer.new(content), path, root_url, endpoints, emit_builtin, framework_cli)
        rescue e
          logger.debug "Error analyzing #{path}: #{e}"
          next
        end
      end

      @result.concat(cli_endpoints(endpoints))
      @result
    end

    private def cli_library?(content : String) : Bool
      content_matches?(content, CLI_LIB_MARKERS) ||
        content_matches?(content, CLP_NAMESPACE) || content_matches?(content, COCONA_NAMESPACE)
    end

    private def cli_evidence?(content : String) : Bool
      return true if cli_library?(content)
      return true if content.matches?(ROOT_COMMAND) || content.matches?(VERB_ATTR)
      return false if content.matches?(WEB_HOST_RE)
      content.matches?(MAIN_ARGS) || content.matches?(GET_CMD_ARGS)
    end

    private def csharp_binary_name(assemblies : Array(Tuple(String, String)), path : String) : String
      expanded = Noir::PathScope.expand(File.dirname(path))
      assemblies.each do |name, dir|
        return name if expanded == dir || expanded.starts_with?("#{dir}/")
      end
      stem = File.basename(path, ".cs")
      if stem == "Program" || stem == "Main" || stem == "Cli" || stem == "App"
        if name = cli_directory_binary_name(path)
          return name
        end
      end
      stem
    end

    private def scan(lexer : Noir::CSharpLexer, path : String, root_url : String, endpoints : Hash(String, Endpoint),
                     emit_builtin : Bool, framework_cli : Bool)
      parser = Noir::CSharpDeclParser.new(lexer)
      current_url = root_url
      variables = {} of String => String
      enclosing = nil.as(Noir::CSharpDecl::Call?)
      commands = [] of Tuple(Int32, String)
      parser.calls(CALLS).each do |call|
        # Attribute arguments have the same parentheses as constructors.
        next if call.name.in?("RootCommand", "Command", "Option", "Argument") && !call.constructor
        line = call.row + 1
        case call.name
        when "RootCommand"
          parser.assigned_name(call).try { |name| variables[name] = root_url }
        when "Command", "AddCommand"
          label = call.literal || next
          current_url = "#{root_url}/#{label}"
          commands << {call.start, current_url}
          parser.assigned_name(call).try { |name| variables[name] = current_url }
          fetch_endpoint(endpoints, current_url, path, line)
        when "AddOption", "AddGlobalOption", "AddArgument"
          enclosing = call
        when "Option", "Argument"
          label = call.literal || next
          parent = enclosing
          receiver = parent.receiver if parent && call.start < parent.close
          url = variables[receiver]? || current_url
          kind = call.name == "Option" ? "flag" : "argument"
          fetch_endpoint(endpoints, url, path, line).push_param(Param.new(label.lstrip('-'), "", kind))
        when "GetEnvironmentVariable"
          next unless emit_builtin && call.receiver == "Environment"
          if key = call.literal
            fetch_endpoint(endpoints, root_url, path, line).push_param(Param.new(key, "", "env"))
          end
        end
      end

      current_url = root_url
      cursor = 0
      parser.each_attribute(ATTRS) do |offset, attr, member|
        while (command = commands[cursor]?) && command[0] < offset
          current_url = command[1]
          cursor += 1
        end
        line = attr.line + 1
        case attr.name
        when "Verb", "Command"
          if label = attr.args.first?.try(&.literal)
            current_url = "#{root_url}/#{label}"
            fetch_endpoint(endpoints, current_url, path, line)
          end
        when "Option", "CommandOption"
          name = attr_option_name(attr.text) || (member if framework_cli)
          fetch_endpoint(endpoints, current_url, path, line).push_param(Param.new(name, "", "flag")) if name
        when "CommandParameter"
          if label = attr.text.match(/[<\[]([A-Za-z0-9_-]+)[>\]]/)
            fetch_endpoint(endpoints, current_url, path, line).push_param(Param.new(label[1], "", "argument"))
          end
        when "Argument"
          next unless framework_cli
          if name = attr_argument_name(attr.text) || member
            fetch_endpoint(endpoints, current_url, path, line).push_param(Param.new(name, "", "argument"))
          end
        end
      end
      if emit_builtin && (argv = lexer.masked_source.match(MAIN_ARGS).try(&.[1]))
        argv_re = /\b#{Regex.escape(argv)}\s*\[\s*(\d+)\s*\]/
        lexer.masked_lines.each_with_index do |line, index|
          line.scan(argv_re) do |read|
            fetch_endpoint(endpoints, root_url, path, index + 1).push_param(Param.new("arg#{read[1]}", "", "argument"))
          end
        end
      end
    end

    private def attr_option_name(body : String) : String?
      tokens = [] of String
      body.scan(/"([^"]+)"/) { |m| tokens << m[1] unless m[1].includes?(' ') }
      return if tokens.empty?
      # Spectre packs "-n|--name" into one token.
      long = nil
      short = nil
      tokens.each do |tok|
        tok.split('|').each do |part|
          part = part.strip
          if part.starts_with?("--")
            long ||= part.lstrip('-')
          elsif part.starts_with?("-")
            short ||= part.lstrip('-')
          else
            long ||= part
          end
        end
      end
      long || short
    end

    # McMaster `[Argument(0, "name")]` carries an explicit quoted name;
    # bare `[Argument(0)]` / Cocona's `[Argument]` do not (nil -> caller
    # falls back to the annotated member name).
    private def attr_argument_name(body : String?) : String?
      return unless body
      # Only a space-free double-quoted token is an explicit argument name;
      # skip McMaster's `Description = "some help text"` named-property form
      # (mirrors attr_option_name), falling back to the member name otherwise.
      body.scan(/"([^"]+)"/) do |m|
        return m[1] unless m[1].includes?(' ')
      end
      nil
    end

    private def collect_csproj_names : Array(Tuple(String, String))
      out = [] of Tuple(String, String)
      get_files_by_extension(".csproj").each do |path|
        begin
          content = read_file_content(path)
        rescue
          next
        end
        name = content.match(/<AssemblyName>\s*([^<\s]+)\s*<\/AssemblyName>/).try(&.[1]) ||
               File.basename(path, ".csproj")
        out << {name, Noir::PathScope.expand(File.dirname(path))}
      end
      out.sort_by! { |(_n, dir)| -dir.size }
      out
    end
  end
end
