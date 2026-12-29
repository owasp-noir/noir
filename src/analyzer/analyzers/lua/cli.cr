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
    ARG_IDX = /(?<!\w)arg\s*\[\s*(\d+)\s*\](?!\s*=(?!=))/
    # `local arg = ngx.arg` makes the bare `arg[1]` that same chunk/eof pair.
    NGX_ARG_ALIAS = /\barg\s*=\s*ngx\.arg\b/
    MARKERS       = /\brequire\b|\bargparse\s*\(|\barg\s*\[/

    def analyze
      endpoints = {} of String => Endpoint
      get_files_by_extension(".lua").each do |path|
        next if file_role(path, Noir::FileRole::CLI_SPEC).test?
        begin
          content = read_file_content(path)
          next unless content.matches?(MARKERS)
          index = Noir::LuaSourceIndex.new(content)
          # An OpenResty filter may also read environment variables. Require a
          # real argv read or a CLI library before attributing those reads.
          argv = [] of Tuple(String, Int32)
          unless index.code.matches?(NGX_ARG_ALIAS)
            index.code.scan(ARG_IDX) do |match|
              start = index.mask.begin(match)
              argv << {match[1], index.offsets.line(start)} unless index.member_at?(start)
            end
          end

          emit_env = true
          cliargs_vars = Set(String).new
          constructors = Set{"argparse"}
          parser_calls = Set(Int32).new
          library = false
          binary = nil
          index.calls.each do |call|
            if !call.receiver && call.name == "require"
              case call.first.try(&.text)
              when "cliargs"
                library = true
                call.assigned.try { |var| cliargs_vars << var }
              when "argparse"
                library = true
                call.assigned.try { |var| constructors << var }
              when "lapis", "lor", "lor.index"
                emit_env = false
              end
            elsif !call.receiver && constructors.includes?(call.name)
              parser_calls << call.start
              binary ||= call.first.try(&.text)
            elsif call.name == "set_name" && cliargs_vars.includes?(call.receiver)
              binary ||= call.first.try(&.text)
            end
          end
          next if argv.empty? && !library && parser_calls.empty?
          root_url = "cli://#{binary || cli_binary_name(path)}"
          var_urls = {} of String => String
          cliargs_vars.each { |var| var_urls[var] = root_url }
          index.calls.each do |call|
            if parser_calls.includes?(call.start) && (var = call.assigned)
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
          argv.each do |number, line|
            fetch_endpoint(endpoints, root_url, path, line).push_param(Param.new("arg#{number}", "", "argument"))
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
