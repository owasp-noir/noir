require "../../../models/analyzer"
require "../../engines/python_engine"
require "../../engines/cli_endpoint_support"

module Analyzer::Python
  # Surfaces the command-line attack surface of Python programs as `cli://`
  # endpoints: one endpoint per (sub)command, with named options
  # (param_type "flag"), positional arguments ("argument"), and consumed
  # environment variables ("env"). Covers stdlib argparse / getopt /
  # sys.argv plus click, typer, fire, docopt, Abseil (absl-py) flags, and
  # Cleo commands.
  class Cli < PythonEngine
    analyzer_for "python_cli"

    include CliEndpointSupport

    alias Syntax = Noir::PythonSourceIndex
    alias Call = Syntax::Call
    WEB_FRAMEWORKS = %w[flask django fastapi starlette sanic aiohttp bottle tornado falcon pyramid quart litestar robyn]
    GROUPS         = %w[add_argument_group add_mutually_exclusive_group]
    COMMANDS       = %w[command group callback]
    MARKERS        = Regex.union("argparse", "click", "typer", "fire", "getopt", "docopt", "flags", "cleo", "argv", "command", "group", "callback")

    def analyze
      endpoints = {} of String => Endpoint
      python_source_files.each do |path|
        content = read_file_content(path)
        next unless content_matches?(content, MARKERS)
        syntax = Syntax.parse(content)
        next unless cli_entrypoint?(syntax)
        root_url = "cli://#{python_binary_name(syntax, path)}"
        scan_argparse(syntax, path, root_url, endpoints)
        scan_decorators(syntax, path, root_url, endpoints)
        scan_cleo(syntax, path, root_url, endpoints)
        scan_stdlib(syntax, path, root_url, endpoints)
      rescue e
        logger.debug "Error analyzing #{path}: #{e}"
      end
      @result.concat(cli_endpoints(endpoints))
      Fiber.yield
      @result
    end

    private def cli_entrypoint?(syntax : Syntax) : Bool
      return true if syntax.imports.any? { |item| item.target == "argparse.ArgumentParser" || item.target.starts_with?("docopt") }
      return true if syntax.calls.any? do |call|
                       call.callee.in?("argparse.ArgumentParser", "typer.Typer", "fire.Fire", "getopt.getopt", "docopt") ||
                       (call.definition_row && COMMANDS.includes?(call.name)) || flag_definition?(call)
                     end
      return true if syntax.main_guard? && syntax.indices.any?(&.receiver.==("sys.argv"))
      syntax.imports.any? { |item| item.target.split('.').first == "cleo" } &&
        syntax.classes.any? { |klass| klass.scope.nil? && klass.bases.includes?("Command") }
    end

    private def flag_definition?(call : Call) : Bool
      call.receiver == "flags" && call.name.starts_with?("DEFINE_")
    end

    private def python_binary_name(syntax : Syntax, path : String) : String
      syntax.calls.each do |call|
        next unless call.name == "ArgumentParser"
        call.args.find(&.keyword.==("prog")).try(&.literal).try { |prog| return prog }
      end
      stem = File.basename(path, ".py")
      if stem == "__main__" || stem == "__init__"
        if name = cli_directory_binary_name(path)
          return name
        end
      end
      stem
    end

    # argparse: walk the parser calls in source order and attribute each
    # add_argument to the command its receiver was most recently assigned
    # (`p = sub.add_parser(...)` reused for every subcommand is common). A
    # receiver used before any assignment (a helper defined above the
    # builder) falls back to its last assignment in the file. Arguments
    # named in `parents=[...]` are copied onto the parser built from them at
    # that point, as argparse does. A parent that is only a template (never
    # run, no `prog=`, no subcommands of its own) gets no row of its own,
    # unless no recognised parser consumes it: then its arguments stay on
    # the root rather than vanish.
    private def scan_argparse(syntax : Syntax, path : String, root_url : String, endpoints : Hash(String, Endpoint))
      calls = syntax.calls
      commands = Set(String).new
      calls.each do |call|
        if call.name == "add_subparsers" || (call.name.starts_with?("parse_") && call.name.ends_with?("args"))
          commands << call.receiver
        end
        if call.name == "ArgumentParser" && call.keyword("prog")
          call.binding.try { |name| commands << name }
        end
      end
      templates = Set(String).new
      calls.each do |call|
        next unless argparse_parser_target(call, root_url)
        argparse_parents(call).each { |name| templates << name unless commands.includes?(name) }
      end
      last_urls = {} of String => String
      has_command = false
      calls.each do |call|
        next unless target = argparse_parser_target(call, root_url)
        var, url = target
        next if var && templates.includes?(var)
        has_command = true
        last_urls[var] = url if var
      end
      return unless has_command

      # Each assignment builds a new parser: {command URL (nil for a
      # template), its arguments so far}. Variables and argument groups point
      # at the parser they held when assigned, so reusing a variable for the
      # next subcommand leaves an earlier group on the earlier one.
      parsers = [] of Tuple(String?, Array(Param))
      var_parser = {} of String => Int32
      calls.each do |call|
        line_no = call.row + 1
        if target = argparse_parser_target(call, root_url)
          var, url = target
          inherited = argparse_parents(call).flat_map { |name| var_parser[name]?.try { |id| parsers[id][1] } || [] of Param }
          url = nil if var && templates.includes?(var)
          var_parser[var] = parsers.size if var
          parsers << {url, inherited.dup}
          # A subcommand is a command even when it takes no arguments.
          if url && (!inherited.empty? || call.name == "add_parser")
            ep = fetch_endpoint(endpoints, url, path, line_no)
            inherited.each { |param| ep.push_param(param) }
          end
        elsif GROUPS.includes?(call.name) && (binding = call.binding)
          owner = call.receiver
          var_parser[binding] = var_parser[owner]? || (parsers << {templates.includes?(owner) ? nil : last_urls[owner]?, [] of Param}).size - 1
          next
        end
        next unless call.name == "add_argument"
        tokens = call.args.take_while(&.keyword.nil?).compact_map(&.literal)
        next unless first = tokens.first?
        param = if first.starts_with?("-")
                  Param.new((tokens.find(&.starts_with?("--")) || first).lstrip('-'), "", "flag")
                else
                  Param.new(first, "", "argument")
                end
        receiver = call.receiver
        if receiver.includes?('(') && (group = Syntax.parse(receiver).calls.first?) && GROUPS.includes?(group.name)
          receiver = group.receiver
        end
        if id = var_parser[receiver]?
          url, params = parsers[id]
          params << param
        else
          url = templates.includes?(receiver) ? nil : last_urls[receiver]?
        end
        fetch_endpoint(endpoints, url, path, line_no).push_param(param) if url
      end
    end

    private def argparse_parser_target(call : Call, root_url : String) : Tuple(String?, String)?
      if call.name == "add_parser"
        name = call.argument(0, "name").try(&.literal) || return
        {call.binding, "#{root_url}/#{name}"}
      elsif call.name == "ArgumentParser" && call.binding
        {call.binding, root_url}
      end
    end

    private def argparse_parents(call : Call) : Array(String)
      call.args.find(&.keyword.==("parents")).try(&.elements) || [] of String
    end

    private def scan_decorators(syntax : Syntax, path : String, root_url : String, endpoints : Hash(String, Endpoint))
      typer = syntax.calls.compact_map { |call| call.binding if call.callee == "typer.Typer" }.to_set
      syntax.calls.select(&.definition_row).group_by(&.definition_row).each do |row, decorators|
        next unless row && (function = syntax.function_rows[row]?)
        command = decorators.reverse_each.find { |call| COMMANDS.includes?(call.name) } || next
        name = command.argument(0, "name").try(&.literal) || function.name.tr("_", "-")
        url = command.callee == "click.group" ? root_url : "#{root_url}/#{name}"
        ep = fetch_endpoint(endpoints, url, path, command.row + 1)
        decorators.each do |call|
          case call.name
          when "option"
            flags = call.args.take_while(&.keyword.nil?).compact_map(&.literal).select(&.starts_with?('-'))
            flag = flags.find(&.starts_with?("--")) || flags.first?
            ep.push_param(Param.new(flag.lstrip('-'), "", "flag")) if flag
            add_env(ep, call)
          when "argument"
            call.args.first?.try(&.literal).try { |arg| ep.push_param(Param.new(arg, "", "argument")) }
          end
        end
        next unless typer.includes?(command.receiver)
        function.params.each do |param|
          Syntax.parse("#{param.type}\n#{param.default}").calls.each do |marker|
            next unless marker.callee.in?("typer.Option", "typer.Argument")
            ep.push_param(Param.new(param.name, "", marker.name == "Option" ? "flag" : "argument"))
            add_env(ep, marker)
          end
        end
      end
    end

    private def add_env(endpoint : Endpoint, call : Call)
      call.args.find(&.keyword.==("envvar")).try(&.literal).try { |env| endpoint.push_param(Param.new(env, "", "env")) }
    end

    private def scan_cleo(syntax : Syntax, path : String, root_url : String, endpoints : Hash(String, Endpoint))
      syntax.classes.each do |klass|
        next unless klass.scope.nil? && klass.bases.includes?("Command")
        name = syntax.assignments.find { |item| item.scope == klass.row && item.name == "name" }.try(&.literal) || next
        ep = fetch_endpoint(endpoints, "#{root_url}/#{name}", path, klass.body_row + 1)
        syntax.calls.each do |call|
          next unless (klass.row..klass.end_row).includes?(call.row) && call.callee.in?("self.argument", "self.option")
          key = call.args.first?.try(&.literal) || next
          ep.push_param(Param.new(key, "", call.name == "argument" ? "argument" : "flag"))
        end
      end
    end

    private def scan_stdlib(syntax : Syntax, path : String, root_url : String, endpoints : Hash(String, Endpoint))
      emit_env = syntax.imports.none? { |item| WEB_FRAMEWORKS.includes?(item.target.split('.').first) }
      if emit_env
        syntax.reads.each do |read|
          next unless read.receiver == "os.environ"
          fetch_endpoint(endpoints, root_url, path, read.row + 1).push_param(Param.new(read.key, "", "env"))
        end
      end
      if syntax.main_guard?
        syntax.indices.each do |index|
          next if index.receiver != "sys.argv" || index.key == "0"
          fetch_endpoint(endpoints, root_url, path, index.row + 1).push_param(Param.new("arg#{index.key}", "", "argument"))
        end
      end
      syntax.calls.each do |call|
        if flag_definition?(call)
          name = call.argument(0, "name").try(&.literal) || next
          fetch_endpoint(endpoints, root_url, path, call.row + 1).push_param(Param.new(name, "", "flag"))
        end
        case call.callee
        when "os.getenv"
          next unless emit_env
          key = call.argument(0, "key").try(&.literal) || next
          fetch_endpoint(endpoints, root_url, path, call.row + 1).push_param(Param.new(key, "", "env"))
        when "fire.Fire"
          fetch_endpoint(endpoints, root_url, path, call.row + 1)
        when "getopt.getopt"
          spec = call.argument(1, "shortopts").try(&.literal) || next
          ep = fetch_endpoint(endpoints, root_url, path, call.row + 1)
          spec.each_char { |ch| ep.push_param(Param.new(ch.to_s, "", "flag")) unless ch == ':' }
          call.argument(2, "longopts").try(&.strings).try &.each do |flag|
            ep.push_param(Param.new(flag.rstrip('='), "", "flag"))
          end
        end
      end
    end
  end
end
