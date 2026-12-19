require "../../../models/analyzer"
require "../../engines/cli_endpoint_support"

module Analyzer::Zig
  # Surfaces the command-line attack surface of Zig programs as `cli://`
  # endpoints: zig-clap param strings, zig-cli literals, zig-args struct
  # fields, yazap App/Arg builder calls, plus std.process argv / env reads.
  # Line-scan, merged by URL.
  class Cli < Analyzer
    analyzer_for "zig_cli"

    include CliEndpointSupport

    # zig-clap multiline param string lines (each begins with `\\`).
    CLAP_FLAG = /\\\\\s*(?:-[A-Za-z0-9]\s*,\s*)?--([A-Za-z0-9][\w-]*)/
    CLAP_ARG  = /\\\\\s*<([A-Za-z_]\w*)>/
    # zig-cli struct literals. (Only flags are extracted: a `.name` literal is
    # ambiguous between the app name, a subcommand, and a positional-arg name,
    # so subcommand extraction from zig-cli is a follow-up.)
    CLI_LONG         = /\.long_name\s*=\s*"(-{0,2}[A-Za-z0-9][\w-]*)"/
    CLI_LONG_CODE_RE = /\.long_name\s*=/
    # builtin.
    ARGS_IDX = /\bargs\s*\[\s*(\d+)\s*\]/
    GET_ENV  = /\b(?:std\.process\.getEnvVarOwned\s*\(\s*[\w.]+\s*,\s*"([^"]+)"|(?:std\.)?posix\.getenv\s*\(\s*"([^"]+)")/

    # zig-args: `argsParser.parseForCurrentProcess(Options, allocator, .print)`
    # / `argsParser.parse(Options, &iterator, allocator, .print)`. The
    # receiver MUST be the local alias bound to `@import("args")` (captured
    # via ARGS_IMPORT_ALIAS_RE below) -- otherwise an unrelated `.parse(...)`
    # call on some other receiver (e.g. a URI parser also exposing a `parse`
    # method) could be mistaken for the CLI's option struct. The type name is
    # resolved to its `const <Name> = struct { ... };` declaration (or, for
    # an inline anonymous struct literal, the call site itself) and every
    # top-level field becomes a flag.
    ARGS_IMPORT_ALIAS_RE = /\b(?:pub\s+)?const\s+(\w+)\s*=\s*@import\s*\(\s*"args"\s*\)/

    # yazap: `App.init(...)`, `app.rootCommand()`, `app.createCommand("name", ...)`
    # and `<receiver>.addArg(Arg.positional/booleanOption/singleValueOption(...))`.
    # Receiver variables are mapped to their command URL incrementally, in
    # the SAME forward pass as the addArg scan (see `analyze` below), so a
    # variable reused across subcommands (e.g. a generic `cmd`) resolves to
    # whichever command was assigned to it as of that line, never a
    # whole-file map where a later reassignment retroactively overwrites an
    # earlier addArg's receiver.
    YAZAP_ROOT_RE         = /(\w+)\s*=\s*\w+\.rootCommand\s*\(\s*\)/
    YAZAP_SUBCMD_RE       = /(\w+)\s*=\s*\w+\.createCommand\s*\(\s*"([^"]+)"/
    YAZAP_ADD_ARG_RE      = /(\w+)\.addArg\s*\(\s*Arg\.(positional|booleanOption|singleValueOption)\s*\(\s*"([^"]+)"/
    YAZAP_SUBCMD_CODE_RE  = /(\w+)\s*=\s*\w+\.createCommand\s*\(/
    YAZAP_ADD_ARG_CODE_RE = /(\w+)\.addArg\s*\(\s*Arg\.(positional|booleanOption|singleValueOption)\s*\(/

    MARKERS = /@import\s*\(\s*"cli"\s*\)|@import\s*\(\s*"clap"\s*\)|@import\s*\(\s*"args"\s*\)|@import\s*\(\s*"yazap"\s*\)|\b(?:std\.)?process\.argsAlloc\s*\(|\bclap\.(?:parseParamsComptime|parse)\b|\bcli\.(?:Command|App|Runner)\b/
    # Run evidence checks against comment/string-masked code. Imports are
    # resolved separately from the comment-stripped view because their module
    # names live inside string literals.
    IMPORT_CALL_RE      = /@import\s*\(/
    IMPORT_RE           = /\A@import\s*\(\s*"([^"]+)"\s*\)/
    STRONG_API_MARKERS  = /\b(?:std\.)?process\.argsAlloc\s*\(|\bclap\.(?:parseParamsComptime|parse)\b|\bcli\.(?:Command|App|Runner)\b/
    WEB_MODULES         = Set{"zap", "jetzig", "httpz", "tokamak"}
    GET_ENV_CODE_RE     = /\b(?:std\.process\.getEnvVarOwned\s*\(|(?:std\.)?posix\.getenv\s*\()/
    ARGS_IMPORT_CODE_RE = /\b(?:pub\s+)?const\s+(\w+)\s*=\s*@import\s*\(/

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
          prepared = Noir::ZigCalleeExtractor.prepare(content)
          code = prepared[:non_code]
          comment_stripped = prepared[:comments]
          line_starts = prepared[:line_starts]
          imports = Set(String).new
          code.scan(IMPORT_CALL_RE) do |m|
            offset = m.begin(0) || 0
            if imported = (comment_stripped[offset..]? || "").match(IMPORT_RE)
              imports << imported[1]
            end
          end

          has_strong_marker = imports.includes?("cli") || imports.includes?("clap") || code.matches?(STRONG_API_MARKERS)
          has_args_import = imports.includes?("args")
          has_yazap_import = imports.includes?("yazap")
          next unless has_strong_marker || has_args_import || has_yazap_import

          binary = cli_binary_name(path)
          root_url = "cli://#{binary}"
          emit_env = imports.none? { |name| WEB_MODULES.includes?(name) }
          raw_lines = content.each_line.to_a
          code_lines = code.each_line.to_a
          comment_lines = comment_stripped.each_line.to_a

          # Only pre-seed the root endpoint for strong CLI indicators; a bare
          # args/yazap import needs alias/API-usage evidence below first.
          fetch_endpoint(endpoints, root_url, path, 1) if has_strong_marker

          args_alias = has_args_import ? zig_args_alias(code, comment_stripped) : nil
          scan_zig_args(code, line_starts, code_lines, path, root_url, endpoints, args_alias) if args_alias
          yazap_cmd_urls = {} of String => String

          raw_lines.each_with_index do |line, index|
            line_no = index + 1
            code_line = code_lines[index]? || ""
            comment_line = comment_lines[index]? || ""
            # Cheap substring gates before the per-line PCRE2 scans — most
            # source lines never touch clap param strings, yazap builders, or
            # argv/env accessors.
            if line.lstrip.starts_with?("\\\\")
              if m = line.match(CLAP_FLAG)
                fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new(m[1], "", "flag"))
              elsif m = line.match(CLAP_ARG)
                fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new(m[1].downcase, "", "argument"))
              end
            end
            if code_match = code_line.match(CLI_LONG_CODE_RE)
              source_fragment = comment_line[(code_match.begin(0) || 0)..]? || ""
              if m = source_fragment.match(CLI_LONG)
                fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new(m[1].lstrip('-'), "", "flag"))
              end
            end
            if code_line.includes?("args") && (m = code_line.match(ARGS_IDX))
              fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new("arg#{m[1]}", "", "argument")) unless m[1] == "0"
            end
            # Update the receiver->URL map for this line BEFORE resolving
            # addArg below, so the map always reflects the state as of the
            # current line (not a whole-file precompute that a later
            # reassignment could retroactively overwrite).
            if m = code_line.match(YAZAP_ROOT_RE)
              yazap_cmd_urls[m[1]] = root_url
            elsif code_match = code_line.match(YAZAP_SUBCMD_CODE_RE)
              source_fragment = comment_line[(code_match.begin(0) || 0)..]? || ""
              if m = source_fragment.match(YAZAP_SUBCMD_RE)
                if m[1] == code_match[1]
                  cmd_url = "#{root_url}/#{m[2]}"
                  yazap_cmd_urls[m[1]] = cmd_url
                  fetch_endpoint(endpoints, cmd_url, path, line_no)
                end
              end
            end
            if code_match = code_line.match(YAZAP_ADD_ARG_CODE_RE)
              source_fragment = comment_line[(code_match.begin(0) || 0)..]? || ""
              if m = source_fragment.match(YAZAP_ADD_ARG_RE)
                if m[1] == code_match[1] && m[2] == code_match[2]
                  url = yazap_cmd_urls[m[1]]? || root_url
                  ep = fetch_endpoint(endpoints, url, path, line_no)
                  param_type = m[2] == "positional" ? "argument" : "flag"
                  ep.push_param(Param.new(m[3], "", param_type))
                end
              end
            end
            if emit_env
              code_line.scan(GET_ENV_CODE_RE) do |env_call|
                source_fragment = comment_line[(env_call.begin(0) || 0)..]? || ""
                if em = source_fragment.match(GET_ENV)
                  name = em[1]? || em[2]?
                  fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new(name, "", "env")) if name
                end
              end
            end
          end
        rescue e
          logger.debug "Error analyzing #{path}: #{e}"
          next
        end
      end
      @result.concat(cli_endpoints(endpoints))
      @result
    end

    # Finds the local identifier bound to `@import("args")`, e.g. `argsParser`
    # in `const argsParser = @import("args");`. Returns nil if the file
    # doesn't declare one (no `@import("args")` evidence to extract from).
    private def zig_args_alias(code : String, comment_stripped : String) : String?
      code.scan(ARGS_IMPORT_CODE_RE) do |m|
        source_fragment = comment_stripped[(m.begin(0) || 0)..]? || ""
        if imported = source_fragment.match(ARGS_IMPORT_ALIAS_RE)
          return m[1] if imported[1] == m[1]
        end
      end
      nil
    end

    # zig-args: locates the Options struct passed to parseForCurrentProcess /
    # parse and surfaces each top-level field as a flag on the root command.
    # Only receivers bound to the file's local `@import("args")` alias
    # (`alias_name`, resolved by the caller via `zig_args_alias`) are
    # honored -- an unbound `.parse(...)` call on some other receiver (e.g.
    # a URI parser also named "parse") is never mistaken for the CLI's
    # option struct. All alias-bound calls are unioned (push_param dedups by
    # name+type) instead of keeping only the first match, so a file with
    # more than one legitimate parse call doesn't silently drop fields from
    # the others.
    private def scan_zig_args(code : String, line_starts : Array(Int32), lines : Array(String), path : String, root_url : String,
                              endpoints : Hash(String, Endpoint), alias_name : String)
      named_re = Regex.new("\\b#{Regex.escape(alias_name)}\\.(?:parseForCurrentProcess|parse)\\s*\\(\\s*([A-Za-z_]\\w*)\\s*[,)]")
      inline_re = Regex.new("\\b#{Regex.escape(alias_name)}\\.(?:parseForCurrentProcess|parse)\\s*\\(\\s*struct\\s*\\{")

      code.scan(named_re) do |m|
        struct_start = find_struct_start(lines, m[1])
        next unless struct_start
        fields = zig_args_struct_fields(lines, struct_start)
        next if fields.empty?
        line_no = Noir::ZigCalleeExtractor.line_at(line_starts, m.begin(0) || 0)
        ep = fetch_endpoint(endpoints, root_url, path, line_no)
        fields.each { |f| ep.push_param(Param.new(f, "", "flag")) }
      end

      code.scan(inline_re) do |m|
        line_no = Noir::ZigCalleeExtractor.line_at(line_starts, m.begin(0) || 0)
        fields = zig_args_struct_fields(lines, line_no - 1)
        next if fields.empty?
        ep = fetch_endpoint(endpoints, root_url, path, line_no)
        fields.each { |f| ep.push_param(Param.new(f, "", "flag")) }
      end
    end

    # Finds the line index of `const <type_name> = struct {` (optionally
    # `pub`/`packed`/`extern`), scanning the whole file since the type is
    # usually declared above the parse call that references it.
    private def find_struct_start(lines : Array(String), type_name : String) : Int32?
      pattern = Regex.new("\\bconst\\s+#{Regex.escape(type_name)}\\b\\s*=\\s*(?:packed\\s+|extern\\s+)?struct\\s*\\{")
      lines.each_with_index do |line, index|
        return index if line.matches?(pattern)
      end
      nil
    end

    # Collects top-level field names of the struct literal opening on
    # `start_index`, stopping at the matching closing brace so nested blocks
    # (e.g. `pub const shorthands = .{...}`) never contribute a field.
    private def zig_args_struct_fields(lines : Array(String), start_index : Int32) : Array(String)
      fields = [] of String
      return fields if start_index < 0 || start_index >= lines.size

      source = lines[start_index..].join("\n")
      chars = source.chars
      open = chars.index('{')
      return fields unless open
      close = Noir::ZigCalleeExtractor.find_matching(chars, open, '{', '}')
      return fields unless close

      curly_depth = 1
      paren_depth = 0
      bracket_depth = 0
      index = open + 1
      while index < close
        case chars[index]
        when '{'
          curly_depth += 1
        when '}'
          curly_depth -= 1
        when '('
          paren_depth += 1
        when ')'
          paren_depth -= 1 if paren_depth > 0
        when '['
          bracket_depth += 1
        when ']'
          bracket_depth -= 1 if bracket_depth > 0
        end

        if curly_depth == 1 && paren_depth == 0 && bracket_depth == 0 && (chars[index].ascii_letter? || chars[index] == '_')
          previous = index - 1
          while previous >= 0 && chars[previous].whitespace?
            previous -= 1
          end
          if previous >= open && (chars[previous] == '{' || chars[previous] == ',')
            finish = index + 1
            while finish < close && (chars[finish].ascii_alphanumeric? || chars[finish] == '_')
              finish += 1
            end
            colon = finish
            while colon < close && chars[colon].whitespace?
              colon += 1
            end
            if colon < close && chars[colon] == ':'
              fields << chars[index...finish].join
              index = finish
              next
            end
          end
        end
        index += 1
      end
      fields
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
