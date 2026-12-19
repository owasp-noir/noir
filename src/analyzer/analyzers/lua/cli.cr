require "../../../models/analyzer"
require "../../engines/cli_endpoint_support"
require "../../../miniparsers/lua_callee_extractor"

module Analyzer::Lua
  # Surfaces the command-line attack surface of Lua programs as `cli://`
  # endpoints: the argparse library (option/flag/argument/command, attributed
  # by receiver variable), the cliargs (lua_cliargs) library
  # (add_argument/add_option/add_flag, attributed by receiver variable), plus
  # `arg` indexing and os.getenv. Line-scan, merged by URL.
  class Cli < Analyzer
    analyzer_for "lua_cli"

    include CliEndpointSupport

    ARGPARSE_CTOR = /(?:local\s+)?([A-Za-z_]\w*)\s*=\s*argparse\s*\(\s*(?:['"]([^'"]*)['"])?/
    SUBCOMMAND    = /(?:local\s+)?(?:([A-Za-z_]\w*)\s*=\s*)?([A-Za-z_]\w*)\s*:\s*command\s*\(\s*['"]([^'"]+)['"]/
    OPTION        = /([A-Za-z_]\w*)\s*:\s*(?:option|flag)\s*\(\s*['"]([^'"]+)['"]/
    ARGUMENT      = /([A-Za-z_]\w*)\s*:\s*argument\s*\(\s*['"]([^'"]+)['"]/
    # `ngx.arg[1]` / `ctx.arg[1]` are field reads (OpenResty body-filter chunk
    # and eof), not argv: the bare global is not preceded by `<word>.`. `..`
    # concatenation (`"x"..arg[1]`) still counts.
    ARG_IDX = /(?<!\w)(?<!\w\.)arg\s*\[\s*(\d+)\s*\]/
    # `local arg = ngx.arg` makes the bare `arg[1]` that same chunk/eof pair.
    NGX_ARG_ALIAS = /\barg\s*=\s*ngx\.arg\b/
    GET_ENV       = /\bos\.getenv\s*\(\s*['"]([^'"]+)['"]/

    CLIARGS_CTOR   = /(?:local\s+)?([A-Za-z_]\w*)\s*=\s*require\s*\(?\s*['"]cliargs['"]/
    CLIARGS_NAME   = /([A-Za-z_]\w*)\s*:\s*set_name\s*\(\s*['"]([^'"]+)['"]/
    CLIARGS_ARG    = /([A-Za-z_]\w*)\s*:\s*add_argument\s*\(\s*['"]([^'"]+)['"]/
    CLIARGS_OPTION = /([A-Za-z_]\w*)\s*:\s*add_option\s*\(\s*['"]([^'"]+)['"]/
    CLIARGS_FLAG   = /([A-Za-z_]\w*)\s*:\s*add_flag\s*\(\s*['"]([^'"]+)['"]/

    MARKERS = /\brequire\s*\(?\s*['"]argparse['"]|\bargparse\s*\(|(?<!\w)(?<!\w\.)arg\s*\[\s*\d+\s*\]|\brequire\s*\(?\s*['"]cliargs['"]/
    WEB_RE  = /\brequire\s*\(?\s*['"](?:lapis|lor)['"]/

    def analyze
      endpoints = {} of String => Endpoint
      get_files_by_extension(".lua").each do |path|
        next if file_role(path, Noir::FileRole::CLI_SPEC).test?
        begin
          content = read_file_content(path)
          next unless content.matches?(MARKERS)
          # `--` / `--[[ ]]` comments and long-bracket strings are not code.
          content = Noir::LuaCalleeExtractor.strip_comments(content)
          content = content.gsub(ARG_IDX, "") if content.matches?(NGX_ARG_ALIAS)
          next unless content.matches?(MARKERS)

          # Pre-scan: variables actually bound to `require("cliargs")`.
          # set_name/add_argument/add_option/add_flag are only trusted when
          # their receiver is one of these — never a same-named method on an
          # unrelated table (e.g. a `logger:set_name(...)` or a
          # `menu:add_option(...)` that happens to sit in the same file).
          cliargs_vars = Set(String).new
          content.each_line do |line|
            if line.includes?("cliargs") && (m = line.match(CLIARGS_CTOR))
              cliargs_vars << m[1]
            end
          end

          # binary: argparse("name") if present, else cliargs :set_name("name")
          # on a tracked cliargs receiver, else file stem.
          argparse_name = content.match(/argparse\s*\(\s*['"]([^'"]+)['"]/)
          cliargs_name = nil
          unless argparse_name
            content.scan(CLIARGS_NAME) do |m|
              if cliargs_vars.includes?(m[1])
                cliargs_name = m
                break
              end
            end
          end
          binary = if argparse_name
                     argparse_name[1]
                   elsif cliargs_name
                     cliargs_name[2]
                   else
                     cli_binary_name(path)
                   end
          root_url = "cli://#{binary}"
          emit_env = !content.matches?(WEB_RE)
          var_urls = {} of String => String
          argparse_urls = {} of String => String

          content.each_line.with_index do |line, index|
            line_no = index + 1
            if line.includes?("argparse") && (m = line.match(ARGPARSE_CTOR))
              var_urls[m[1]] = root_url
              argparse_urls[m[1]] = root_url
            end
            if line.includes?("command") && (m = line.match(SUBCOMMAND)) && (parent_url = argparse_urls[m[2]]?)
              url = "#{parent_url}/#{m[3]}"
              if child = m[1]?
                var_urls[child] = url
                argparse_urls[child] = url
              end
              fetch_endpoint(endpoints, url, path, line_no)
            end
            if (line.includes?("option") || line.includes?("flag")) && (m = line.match(OPTION)) && var_urls.has_key?(m[1])
              fetch_endpoint(endpoints, var_urls[m[1]], path, line_no).push_param(Param.new(opt_long(m[2]), "", "flag"))
            end
            if line.includes?("argument") && (m = line.match(ARGUMENT)) && var_urls.has_key?(m[1])
              fetch_endpoint(endpoints, var_urls[m[1]], path, line_no).push_param(Param.new(m[2], "", "argument"))
            end
            if line.includes?("arg") && line.includes?('[') && (m = line.match(ARG_IDX))
              fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new("arg#{m[1]}", "", "argument"))
            end
            if line.includes?("cliargs") && (m = line.match(CLIARGS_CTOR))
              var_urls[m[1]] = root_url
            end
            if line.includes?("add_argument") && (m = line.match(CLIARGS_ARG)) && var_urls.has_key?(m[1])
              fetch_endpoint(endpoints, var_urls[m[1]], path, line_no).push_param(Param.new(m[2], "", "argument"))
            end
            if line.includes?("add_option") && (m = line.match(CLIARGS_OPTION)) && var_urls.has_key?(m[1])
              fetch_endpoint(endpoints, var_urls[m[1]], path, line_no).push_param(Param.new(cliargs_opt_long(m[2]), "", "flag"))
            end
            if line.includes?("add_flag") && (m = line.match(CLIARGS_FLAG)) && var_urls.has_key?(m[1])
              fetch_endpoint(endpoints, var_urls[m[1]], path, line_no).push_param(Param.new(cliargs_opt_long(m[2]), "", "flag"))
            end
            if emit_env && line.includes?("getenv")
              line.scan(GET_ENV) { |em| fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new(em[1], "", "env")) }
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

    # argparse alias spec ("-p --port" / "--port") -> long name without dashes.
    private def opt_long(raw : String) : String
      tokens = raw.split(/\s+/)
      long = tokens.find(&.starts_with?("--")) || tokens.find(&.starts_with?("-")) || tokens.first?
      (long || raw).lstrip('-')
    end

    # cliargs alias spec ("-o, --output=DEST" / "-v, --[no-]verbose") -> long name.
    private def cliargs_opt_long(raw : String) : String
      tokens = raw.split(',').map(&.strip)
      long = tokens.find(&.starts_with?("--")) || tokens.find(&.starts_with?("-")) || tokens.first?
      name = (long || raw).lstrip('-')
      name = name.gsub("[no-]", "")
      name.split('=').first
    end

    private def cli_binary_name(path : String) : String
      stem = File.basename(path, ".lua")
      if stem == "main" || stem == "cli" || stem == "init"
        if name = cli_directory_binary_name(path)
          return name
        end
      end
      stem
    end
  end
end
