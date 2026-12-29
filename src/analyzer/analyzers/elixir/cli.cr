require "../../../miniparsers/elixir_source_index"
require "../../../models/analyzer"
require "../../engines/cli_endpoint_support"

module Analyzer::Elixir
  # One command per binary. OptionParser declares flags, while argv and
  # Optimus also identify CLI modules that read environment variables.
  class Cli < Analyzer
    analyzer_for "elixir_cli"

    include CliEndpointSupport

    private alias Index = Noir::ElixirSourceIndex
    private MODULE_OWNER = ["defmodule"]

    # @flags can supply the value of strict: or switches:. @opts can
    # instead hold the complete options argument, including aliases.
    private record Declaration, keys : Array(String)?, flags : Array(String)?
    private alias Attributes = Hash(Tuple(Int32, String), Declaration)

    def analyze
      endpoints = {} of String => Endpoint
      files = get_files_by_extension(".ex") + get_files_by_extension(".exs")

      files.each do |path|
        next if file_role(path, Noir::FileRole::CLI_TEST).test?
        begin
          content = read_file_content(path)
          # An argv read alone cannot contribute a flag or an env name.
          env = content.includes?("get_env") || content.includes?("fetch_env")
          parser = content.includes?("OptionParser")
          next unless (parser && (content.includes?("switches") || content.includes?("strict"))) ||
                      (env && (parser || content.includes?("System.argv") || content.includes?("Optimus")))

          syntax = Index.parse(content)
          endpoint = nil
          seen = nil
          each_input(syntax, env) do |name, type, line, count|
            current = endpoint ||= fetch_endpoint(endpoints, "cli://#{cli_binary_name(path)}", path, line)
            if count == 1 && current.params.empty?
              current.push_param(Param.new(name, "", type))
              next
            end
            # CLI inputs carry only a name and kind. Index that pair once
            # rather than rescanning every preceding flag for each input.
            names = seen ||= begin
              inputs = Set(Tuple(String, String)).new(current.params.size + count)
              current.params.each { |param| inputs << {param.name, param.request_type} }
              inputs
            end
            current.params << Param.new(name, "", type) if names.add?({name, type})
          end
        rescue e
          logger.debug "Error analyzing #{path}: #{e}"
          next
        end
      end
      @result.concat(cli_endpoints(endpoints))
      @result
    end

    private def each_input(syntax : Index, env : Bool, & : String, String, Int32, Int32 ->) : Nil
      scopes = env ? env_scopes(syntax) : nil
      attributes = nil
      used = nil
      syntax.each_unquoted_call do |call|
        if call.target.starts_with?('@') && (owner = call.owner) && syntax.calls[owner].target == "defmodule"
          table = attributes ||= Attributes.new
          declare(table, owner, call)
        elsif Index.option_parser?(call.target) && call.arity == 2
          option = call.options["strict"]? || call.options["switches"]?
          keys = option.try(&.list_keys)
          unless keys
            next unless attributes
            ref = option || (call.args.last? if call.options.empty?)
            next unless ref && ref.text.starts_with?('@')
            value = attributes[{module_id(syntax, call), ref.text}]? || next
            keys = (option ? value.keys : value.flags) || next
            # References to the same snapshot share an immutable list.
            lists = used ||= Set(Array(String)).new.compare_by_identity
            next unless lists.add?(keys)
          end
          keys.each do |key|
            # --dry-run maps to :dry_run. A dash in the atom itself
            # cannot match, and '=' starts the option value.
            next if key.empty? || key.includes?('-') || key.includes?('=')
            name = key.gsub('_', '-')
            yield name, "flag", call.row + 1, keys.size
          end
        elsif scopes && env_read?(call)
          key = call.literal(0) || next
          next unless scopes.includes?(module_id(syntax, call))
          yield key, "env", call.row + 1, 1
        end
      end
    end

    # Capture references at declaration time. Later writes, including
    # nonliteral values, must not change an earlier @opts snapshot.
    private def declare(table : Attributes, owner : Int32, call : Index::Call) : Nil
      key = {owner, call.target}
      if call.options.empty?
        arg = call.args.first?
        if arg && (keys = arg.list_keys)
          table[key] = Declaration.new(keys, nil)
        elsif arg && arg.text.starts_with?('@') && (previous = table[{owner, arg.text}]?)
          table[key] = previous
        else
          table.delete(key)
        end
      else
        option = call.options["strict"]? || call.options["switches"]?
        flags = option.try { |value| value.list_keys || table[{owner, value.text}]?.try(&.keys) }
        table[key] = Declaration.new(call.options.keys, flags)
      end
    end

    private def module_id(syntax : Index, call : Index::Call) : Int32
      syntax.owner(call, MODULE_OWNER).try(&.id) || -1
    end

    # Reads can precede argv. A sibling module neither supplies the CLI
    # marker nor suppresses this module's inputs by importing a web library.
    private def env_scopes(syntax : Index) : Set(Int32)
      cli = Set(Int32).new
      web = Set(Int32).new
      syntax.each_unquoted_call do |call|
        target = call.target.lchop("Elixir.")
        if (Index.option_parser?(call.target) && call.arity.in?(1, 2)) ||
           (target == "System.argv" && call.arity == 0) || target.in?("Optimus.new", "Optimus.new!")
          cli << module_id(syntax, call)
        elsif target.in?("use", "import") && call.value(0).to_s.lchop("Elixir.").partition('.').first.in?("Phoenix", "Plug", "Bandit")
          web << module_id(syntax, call)
        end
      end
      cli - web
    end

    private def env_read?(call : Index::Call) : Bool
      return false if call.pipe_input
      case call.target.lchop("Elixir.")
      when "System.get_env"                        then call.arity.in?(1, 2)
      when "System.fetch_env", "System.fetch_env!" then call.arity == 1
      else                                              false
      end
    end

    private def cli_binary_name(path : String) : String
      stem = File.basename(path, File.extname(path))
      if stem == "main" || stem == "cli" || stem == "app"
        if name = cli_directory_binary_name(path)
          return name
        end
      end
      stem
    end
  end
end
