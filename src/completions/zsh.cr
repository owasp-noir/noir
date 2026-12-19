require "./shell"

module Noir::Completions::Zsh
  extend self

  alias Arg = Noir::CLI::ScanFlags::Arg

  def script : String
    <<-SCRIPT
      #compdef noir

      _noir() {
        local -a commands formats
        commands=(
      #{command_descriptions}
        )

        # Normalize leading globals before indexing the verb. Completion
        # provides a local copy of words and CURRENT for this call.
        while (( CURRENT > 2 )); do
          case "${words[2]}" in
            #{Noir::CLI::Catalog::GLOBAL_FLAGS.join("|")}) shift words; (( CURRENT-- )) ;;
            *) break ;;
          esac
        done

        if (( CURRENT == 2 )) && [[ $PREFIX != -* ]]; then
          _describe -t commands 'noir command' commands || _files
          return
        fi

        case "${words[2]}" in
      #{subcommand_branches}
          #{Noir::Completions::INSPECT_COMMANDS.join("|")})
            formats=(#{Noir::CLI::Catalog::INSPECT_FORMATS.join(" ")}) ;;
          *)
            formats=(#{Noir::OutputFormats::NAMES.join(" ")}) ;;
        esac

        _arguments \\
      #{argument_specs(Noir::CLI::ScanFlags::FLAGS, dynamic_format: true)} \\
          '*:path:_files'
      }

      # compinit autoloads this file on the first Tab. Run the function
      # immediately in that case, or register it when sourced directly.
      if [[ ${funcstack[1]} == _noir ]]; then
        _noir "$@"
      else
        compdef _noir noir
      fi
      SCRIPT
  end

  private def command_descriptions : String
    Noir::CLI::Catalog::COMMANDS.map do |command|
      "    #{Noir::Completions.quote("#{command.name}:#{command.summary}")}"
    end.join("\n")
  end

  private def subcommand_branches : String
    Noir::CLI::Catalog.completable.map do |(name, values)|
      body = "    #{name})\n"
      # Treat the verb as argv[0] so _arguments can count positionals
      # correctly even if the user put a flag before the action.
      body += "      shift words; (( CURRENT-- ))\n      _arguments \\\n"
      body += argument_specs(Noir::Completions.flags_for(name))
      body += " '*:path:_files'" if name.in?("check", "compare", "diff")
      if name == "help"
        body += " \\\n        '1:command:_describe -t commands command commands'"
      elsif !values.empty?
        body += " \\\n        '1:#{name}:(#{values.join(" ")})'"
      end
      "#{body}\n      return ;;"
    end.join("\n")
  end

  private def argument_specs(flags : Array(Noir::Completions::Flag), dynamic_format : Bool = false) : String
    flags.map do |flag|
      spec = argument_spec(flag, dynamic_format && flag.long == "--format")
      "        #{spec}"
    end.join(" \\\n")
  end

  # The '=' suffix on a long option accepts both --flag value and
  # --flag=value. Keep the plain names in the mutual exclusion group.
  private def argument_spec(flag : Noir::Completions::Flag, dynamic_format : Bool) : String
    body = Noir::Completions.quote("[#{flag.description}]#{value_spec(flag, dynamic_format)}")
    long = flag.takes_value? ? "#{flag.long}=" : flag.long
    return "#{long}#{body}" if flag.shorts.empty?

    names = flag.shorts + [long]
    "#{Noir::Completions.quote("(#{flag.names.join(" ")})")}{#{names.join(",")}}#{body}"
  end

  private def value_spec(flag : Noir::Completions::Flag, dynamic_format : Bool) : String
    return ":format:compadd -a formats" if dynamic_format
    case flag.arg
    in Arg::None           then ""
    in Arg::Value          then ":#{flag.hint}:"
    in Arg::File           then ":#{flag.hint}:_files"
    in Arg::Url            then ":#{flag.hint}:_urls"
    in Arg::Choice         then ":#{flag.hint}:(#{flag.choice_list})"
    in Arg::OptionalChoice then "::#{flag.hint}:(#{flag.choice_list})"
    end
  end
end
