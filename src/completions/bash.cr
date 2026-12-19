require "./shell"

module Noir::Completions::Bash
  extend self

  def script : String
    <<-SCRIPT
      # Read one candidate per line. Command substitution would split paths
      # containing spaces and expand wildcard characters a second time.
      _noir_files() {
        local file
        compopt -o filenames 2>/dev/null || :
        while IFS= read -r file; do
          COMPREPLY+=("${file}")
        done < <(compgen -f -- "${cur}")
      }

      _noir_completions() {
        local cur prev cmd opts actions i=1 word
        local commands="#{Noir::CLI::Catalog::NAMES.join(" ")}"
        COMPREPLY=()
        cur="${COMP_WORDS[COMP_CWORD]}"
        prev="${COMP_WORDS[COMP_CWORD-1]}"

        # The router accepts global flags before a command.
        while (( i < COMP_CWORD )); do
          case "${COMP_WORDS[i]}" in
            #{Noir::CLI::Catalog::GLOBAL_FLAGS.join("|")}) ((i+=1)) ;;
            *) break ;;
          esac
        done
        if (( i == COMP_CWORD )) && [[ ${cur} != -* ]]; then
          COMPREPLY=( $(compgen -W "${commands}" -- "${cur}") )
          if [[ ${#COMPREPLY[@]} -eq 0 ]]; then
            _noir_files
          fi
          return 0
        fi

        cmd="${COMP_WORDS[i]}"
        # Bash normally splits --option=value at the equals sign.
        if [[ ${cur} == "=" ]]; then cur=""; fi
        if [[ ${prev} == "=" ]]; then
          prev="${COMP_WORDS[COMP_CWORD-2]}"
        fi

        case "${cmd}" in
      #{subcommand_branches}
          *)
            opts="#{Noir::CLI::ScanFlags::NAMES.join(" ")}"
            case "${cmd}:${prev}" in
              #{Noir::Completions::INSPECT_COMMANDS.flat_map { |verb| ["#{verb}:-f", "#{verb}:--format"] }.join("|")})
                COMPREPLY=( $(compgen -W "#{Noir::CLI::Catalog::INSPECT_FORMATS.join(" ")}" -- "${cur}") )
                return 0 ;;
            esac
            case "${prev}" in
      #{value_branches(Noir::CLI::ScanFlags::FLAGS)}
            esac
            if [[ ${cur} == -* ]]; then
              COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
            else
              _noir_files
            fi
            return 0 ;;
        esac

        # Only offer an action until one has been entered. Skip options
        # and their arguments, e.g. "list -f json <TAB>".
        if [[ ${cur} == -* ]]; then
          COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
        fi
        # Topics like "explain --format" also match a dash prefix.
        for ((i+=1; i<COMP_CWORD; i++)); do
          word="${COMP_WORDS[i]}"
          case "${word}" in
            #{Noir::Completions::ACTION_VALUE_FLAGS.join("|")})
              # In "explain", -f and --format are themselves the topic.
              if [[ ${cmd} == explain ]]; then return 0; fi
              ((i+=1))
              if [[ ${COMP_WORDS[i]} == "=" ]]; then ((i+=1)); fi ;;
            -*) ;;
            *) return 0 ;;
          esac
        done
        COMPREPLY+=( $(compgen -W "${actions}" -- "${cur}") )
        return 0
      }

      complete -F _noir_completions noir
      SCRIPT
  end

  private def subcommand_branches : String
    Noir::CLI::Catalog.completable.map do |(name, values)|
      flags = Noir::Completions.flags_for(name)
      actions = name == "help" ? "${commands}" : values.join(" ")
      body = "    #{name})\n      actions=\"#{actions}\"\n      opts=\"#{flags.flat_map(&.names).join(" ")}\""
      if flags.any?(&.takes_value?)
        body += "\n      case \"${prev}\" in\n#{value_branches(flags)}\n      esac"
      end
      body += "\n      if [[ \"${cur}\" != -* ]]; then _noir_files; return 0; fi" if name.in?("check", "compare", "diff")
      "#{body}\n      ;;"
    end.join("\n")
  end

  private def value_branches(flags : Array(Noir::Completions::Flag)) : String
    flags.select(&.takes_value?).group_by do |flag|
      if flag.arg.file? || flag.arg.url?
        "_noir_files; "
      elsif flag.choices.empty?
        ""
      else
        "COMPREPLY=( $(compgen -W \"#{flag.choice_list}\" -- \"${cur}\") ); "
      end
    end.map do |action, group|
      "        #{group.flat_map(&.names).join("|")}) #{action}return 0 ;;"
    end.join("\n")
  end
end
