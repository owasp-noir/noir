require "../../../miniparsers/zig_source_index"
require "../../../models/analyzer"
require "../../engines/cli_endpoint_support"

module Analyzer::Zig
  # Surfaces the command-line attack surface of Zig programs as `cli://`
  # endpoints: zig-clap param strings, zig-cli literals, zig-args struct
  # fields, yazap App/Arg builder calls, plus std.process argv / env reads.
  # Scan masked code in source order and read literals at matching offsets.
  class Cli < Analyzer
    analyzer_for "zig_cli"

    include CliEndpointSupport

    MARKERS = /@import\s*\((?:\s|\/\/[^\n]*\n)*"(?:cli|clap|args|yazap)"(?:\s|\/\/[^\n]*\n)*\)|\b(?:std\.)?process\.argsAlloc\s*\(|\bclap\.(?:parseParamsComptime|parse)\b|\bcli\.(?:Command|App|Runner)\b/

    IMPORT_CALL = /(?:\bconst\s+(\w+)\s*=\s*)?@import\s*\(/
    IMPORT_NAME = /\G\s*"([^"\\\n]+)"\s*,?\s*\)/
    STRONG_API  = /\b(?:std\.)?process\.argsAlloc\s*\(|\bclap\.(?:parseParamsComptime|parse)\b|\bcli\.(?:Command|App|Runner)\b/
    WEB_MODULES = Set{"zap", "jetzig", "httpz", "tokamak"}

    # zig-clap declarations live in multiline strings, absent from masked code.
    CLAP_FLAG = /^\s*\\\\\s*(?:-[A-Za-z0-9]\s*,\s*)?--([A-Za-z0-9][\w-]*)/
    CLAP_ARG  = /^\s*\\\\\s*<([A-Za-z_]\w*)>/
    CLI_LONG  = /\.\s*long_name\s*=/
    FLAG_NAME = /\G\s*"-{0,2}([A-Za-z0-9][\w-]*)"\s*[,}]/
    ARGS_IDX  = /(?<![\w.])args\s*\[\s*(\d+)\s*\]/
    GET_ENV   = /(?<![\w.])(?:std\s*\.\s*process\s*\.\s*getEnvVarOwned\s*\(\s*[\w.]+(?:\s*\(\s*\))?\s*,|(?:std\s*\.\s*)?posix\s*\.\s*getenv\s*\()/
    ENV_NAME  = /\G\s*"([^"\\\n]+)"\s*,?\s*\)/

    ARGS_PARSE  = /(?<![\w.])(\w+)\s*\.\s*(?:parseForCurrentProcess|parse)\s*\(\s*(?:struct\s*\{|([A-Za-z_]\w*)\s*[,)])/
    STRUCT_DECL = /\bconst\s+(\w+)\s*=\s*(?:packed\s+|extern\s+)?struct\s*\{/

    # Match assignments and uses together: a receiver can be reassigned
    # between two addArg calls, even on the same source line.
    YAZAP_EVENT = /\b(\w+)\s*(?:=\s*\w+\s*\.\s*(rootCommand|createCommand)\s*\(|\.\s*addArg\s*\(\s*Arg\s*\.\s*(positional|booleanOption|singleValueOption)\s*\()/
    YAZAP_NAME  = /\G\s*"([^"\\\n]+)"\s*[,)]/

    # Only the directory prefix is matched against a lowercased path.
    CLI_DIRECTORY   = Noir::FileRole::Convention.new(:test, path: /\/test/, lowercase_path: true)
    CLI_TEST_MARKER = Noir::FileRole::Convention.new(:test, path: /_test\./)

    def analyze
      endpoints = {} of String => Endpoint
      get_files_by_extension(".zig").each do |path|
        next if file_role(path, CLI_DIRECTORY, CLI_TEST_MARKER).test?
        begin
          content = read_file_content(path)
          next unless content.matches?(MARKERS)
          scan_cli(Noir::ZigSourceIndex.new(content), content, path, endpoints)
        rescue e
          logger.debug "Error analyzing #{path}: #{e}"
        end
      end
      @result.concat(cli_endpoints(endpoints))
      @result
    end

    private def scan_cli(syntax, content, path, endpoints)
      imports = Set(String).new
      aliases = Set(Tuple(Int32, String)).new
      syntax.each_runtime_match(IMPORT_CALL) do |m|
        imported = syntax.text_offsets.match(IMPORT_NAME, m.end(0)) || next
        name = imported[1]
        imports << name
        if name == "args" && (local = m[1]?)
          aliases << {syntax.scope_at(m.begin(0)), local}
        end
      end

      clap = imports.includes?("clap")
      strong = imports.includes?("cli") || clap
      syntax.each_runtime_match(STRONG_API) do |m|
        strong = true
        clap = true if m[0].starts_with?("clap.")
      end
      return unless strong || imports.includes?("args") || imports.includes?("yazap")

      root = "cli://#{cli_binary_name(path)}"
      fetch_endpoint(endpoints, root, path, 1) if strong
      scan_zig_args(syntax, path, root, endpoints, aliases) unless aliases.empty?
      scan_yazap(syntax, path, root, endpoints) if imports.includes?("yazap")
      if clap
        content.each_line.with_index do |line, index|
          next unless line.lstrip.starts_with?("\\\\")
          next if syntax.in_test?(syntax.line_starts[index])
          if m = line.match(CLAP_FLAG)
            fetch_endpoint(endpoints, root, path, index + 1).push_param(Param.new(m[1], "", "flag"))
          elsif m = line.match(CLAP_ARG)
            fetch_endpoint(endpoints, root, path, index + 1).push_param(Param.new(m[1].downcase, "", "argument"))
          end
        end
      end

      if imports.includes?("cli") || syntax.code.includes?("cli.")
        syntax.each_runtime_match(CLI_LONG) do |m|
          flag = syntax.text_offsets.match(FLAG_NAME, m.end(0)) || next
          fetch_endpoint(endpoints, root, path, syntax.line_at(m.begin(0))).push_param(Param.new(flag[1], "", "flag"))
        end
      end
      syntax.each_runtime_match(ARGS_IDX) do |m|
        next if m[1] == "0"
        fetch_endpoint(endpoints, root, path, syntax.line_at(m.begin(0))).push_param(Param.new("arg#{m[1]}", "", "argument"))
      end
      return if imports.any? { |name| WEB_MODULES.includes?(name) }
      syntax.each_runtime_match(GET_ENV) do |m|
        name = syntax.text_offsets.match(ENV_NAME, m.end(0)) || next
        fetch_endpoint(endpoints, root, path, syntax.line_at(m.begin(0))).push_param(Param.new(name[1], "", "env"))
      end
    end

    private def scan_yazap(syntax, path, root, endpoints)
      urls = {} of Tuple(Int32, String) => String
      syntax.each_runtime_match(YAZAP_EVENT) do |m|
        pos = m.begin(0)
        receiver = m[1]
        key = {syntax.scope_at(pos), receiver}
        if m[2]? == "rootCommand"
          urls[key] = root
          next
        end
        literal = syntax.text_offsets.match(YAZAP_NAME, m.end(0)) || next
        name = literal[1]
        if m[2]? == "createCommand"
          urls[key] = "#{root}/#{name}"
          fetch_endpoint(endpoints, urls[key], path, syntax.line_at(pos))
        else
          url = root
          syntax.each_scope(pos) do |scope|
            if bound = urls[{scope, receiver}]?
              url = bound
              break
            end
          end
          kind = m[3] == "positional" ? "argument" : "flag"
          fetch_endpoint(endpoints, url, path, syntax.line_at(pos)).push_param(Param.new(name, "", kind))
        end
      end
    end

    # Only accept calls on visible @import("args") aliases. Index named
    # options once per file, so repeated calls never recompile a regex or
    # rescan the whole file for the same struct.
    private def scan_zig_args(syntax, path, root, endpoints, aliases)
      structs = {} of Tuple(Int32, String) => Int32
      syntax.each_runtime_match(STRUCT_DECL) do |m|
        structs[{syntax.scope_at(m.begin(0)), m[1]}] = m.end(0) - 1
      end
      seen = Set(Int32).new
      syntax.each_runtime_match(ARGS_PARSE) do |m|
        pos = m.begin(0)
        visible = false
        named = m[2]?
        open = named ? nil : m.end(0) - 1
        syntax.each_scope(pos) do |scope|
          visible ||= aliases.includes?({scope, m[1]})
          open ||= structs[{scope, named}]? if named
        end
        next unless visible && open && seen.add?(open)
        fields = syntax.field_names(open)
        next if fields.empty?
        ep = fetch_endpoint(endpoints, root, path, syntax.line_at(pos))
        fields.each { |field| ep.push_param(Param.new(field, "", "flag")) }
      end
    end

    private def cli_binary_name(path : String) : String
      stem = File.basename(path, ".zig")
      if stem == "main" || stem == "cli" || stem == "app"
        if name = cli_directory_binary_name(path)
          return name
        end
      end
      stem
    end
  end
end
