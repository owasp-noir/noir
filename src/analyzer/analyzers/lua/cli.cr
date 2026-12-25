require "../../../miniparsers/lua_source_index"
require "../../../models/analyzer"
require "../../engines/cli_endpoint_support"

module Analyzer::Lua
  # Surfaces the command-line attack surface of Lua programs as `cli://`
  # endpoints: the argparse library (option/flag/argument/command, attributed
  # by receiver variable), the cliargs (lua_cliargs) library
  # (add_argument/add_option/add_flag, attributed by receiver variable), plus
  # `arg` indexing and os.getenv. Merged by URL.
  class Cli < Analyzer
    analyzer_for "lua_cli"

    include CliEndpointSupport

    # `ngx.arg[1]` / `ctx.arg[1]` are field reads (OpenResty body-filter chunk
    # and eof), not argv: the bare global is not preceded by `<word>.`. `..`
    # concatenation (`"x"..arg[1]`) still counts.
    ARG_IDX = /(?<!\w)(?<!\w\.)arg\s*\[\s*(\d+)\s*\]/
    # `local arg = ngx.arg` makes the bare `arg[1]` that same chunk/eof pair.
    NGX_ARG_ALIAS = /\barg\s*=\s*ngx\.arg\b/
    MARKERS       = /\brequire\s*\(?\s*['"]argparse['"]|\bargparse\s*\(|(?<!\w)(?<!\w\.)arg\s*\[\s*\d+\s*\]|\brequire\s*\(?\s*['"]cliargs['"]/
    WEB_RE        = /\brequire\s*\(?\s*['"](?:lapis|lor)['"]/

    def analyze
      endpoints = {} of String => Endpoint
      get_files_by_extension(".lua").each do |path|
        next if file_role(path, Noir::FileRole::CLI_SPEC).test?
        begin
          content = read_file_content(path)
          next unless content.includes?("require") || content.matches?(MARKERS)
          index = Noir::LuaSourceIndex.new(content)
          # An OpenResty filter may also read environment variables. Require a
          # real argv read or a CLI library before attributing those reads.
          argv = !index.code.matches?(NGX_ARG_ALIAS) && index.code.matches?(ARG_IDX)
          next unless argv || index.calls.any? { |call| cli_library?(call) }
          emit_env = !index.source.matches?(WEB_RE)
          cliargs_vars = Set(String).new
          binary = nil
          index.calls.each do |call|
            if call.name == "require" && call.first.try(&.text) == "cliargs" && (var = call.assigned)
              cliargs_vars << var
            elsif call.name == "argparse"
              binary ||= call.first.try(&.text)
            elsif call.name == "set_name" && cliargs_vars.includes?(call.receiver)
              binary ||= call.first.try(&.text)
            end
          end
          root_url = "cli://#{binary || cli_binary_name(path)}"
          var_urls = {} of String => String
          cliargs_vars.each { |var| var_urls[var] = root_url }
          index.calls.each do |call|
            if call.name == "argparse" && (var = call.assigned)
              var_urls[var] = root_url
              next
            end
            literal = call.first.try(&.text)
            next unless literal && (receiver = call.receiver)
            if call.name == "getenv" && receiver == "os" && emit_env
              fetch_endpoint(endpoints, root_url, path, call.row).push_param(Param.new(literal, "", "env"))
              next
            end
            target = var_urls[receiver]? || next
            case call.name
            when "command"
              url = "#{target}/#{literal}"
              call.assigned.try { |name| var_urls[name] = url }
              fetch_endpoint(endpoints, url, path, call.row)
            when "argument", "add_argument"
              fetch_endpoint(endpoints, target, path, call.row).push_param(Param.new(literal, "", "argument"))
            when "flag", "option", "add_flag", "add_option"
              name = call.name.starts_with?("add_") ? cliargs_opt_long(literal) : opt_long(literal)
              fetch_endpoint(endpoints, target, path, call.row).push_param(Param.new(name, "", "flag"))
            end
          end
          if argv
            index.code.scan(ARG_IDX) do |m|
              line_no = index.offsets.line(index.mask.begin(m))
              fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new("arg#{m[1]}", "", "argument"))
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

    private def cli_library?(call : Noir::LuaSourceIndex::Call) : Bool
      return false if call.receiver
      return true if call.name == "argparse"
      call.name == "require" && call.first.try(&.text).in?("argparse", "cliargs")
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
