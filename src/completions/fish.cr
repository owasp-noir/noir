require "../cli/catalog"
require "../cli/scan_flags"
require "./shell"

module Noir::Completions::Fish
  extend self

  alias Arg = Noir::CLI::ScanFlags::Arg

  # Guard so scan/global flags only complete under an explicit `noir scan
  # ...` or a bare `noir ...` (v0 compat) — never leaking into `noir cache`,
  # `noir config`, and the other subcommands.
  SCAN_GUARD = "-n __fish_noir_scan_context"

  def script : String
    <<-SCRIPT
      function __fish_noir_args
          set -l cmd (commandline -opc)
          for arg in $cmd[2..-1]
              if not contains -- "$arg" #{Noir::CLI::Catalog::GLOBAL_FLAGS.join(" ")}
                  printf '%s\\n' "$arg"
              end
          end
      end

      function __fish_noir_needs_command
          test (count (__fish_noir_args)) -eq 0
      end

      function __fish_noir_command
          set -l args (__fish_noir_args)
          contains -- "$args[1]" $argv
      end

      function __fish_noir_using_command
          set -l args (__fish_noir_args)
          test "$args[1]" = "$argv[1]"; or return 1
          set -e args[1]
          while test (count $args) -gt 0
              switch "$args[1]"
                  case #{Noir::Completions::ACTION_VALUE_FLAGS.join(" ")}
                      test "$argv[1]" = explain; and return 1
                      test (count $args) -gt 1; or return 1
                      set -e args[1]
                  case '-*'
                  case '*'
                      return 1
              end
              set -e args[1]
          end
          return 0
      end

      function __fish_noir_scan_context
          not __fish_noir_command #{Noir::CLI::Catalog.completable.map(&.first).join(" ")}
      end

      # Suppress file fallback after a management command's action.
      complete -c noir -f -n 'not __fish_noir_scan_context'
      complete -c noir -F -n '__fish_noir_command check'
      complete -c noir -F -n '__fish_noir_command compare'
      complete -c noir -F -n '__fish_noir_command diff'

      # Top-level subcommands
      #{command_completions}

      # Sub-actions per command
      #{action_completions}

      #{command_flags}

      # Scan-time flags (also valid under bare `noir` for v0 compat)
      #{flag_completions}
      SCRIPT
  end

  private def command_completions : String
    width = Noir::CLI::Catalog::NAMES.max_of(&.size)
    Noir::CLI::Catalog::COMMANDS.map do |command|
      "complete -c noir -f -n '__fish_noir_needs_command' " \
      "-a #{command.name.ljust(width)} -d #{Noir::Completions.quote(command.summary)}"
    end.join("\n")
  end

  private def action_completions : String
    Noir::CLI::Catalog.completable.reject { |(_, values)| values.empty? }.map do |(name, values)|
      "complete -c noir -f -n '__fish_noir_using_command #{name}' -a '#{values.join(" ")}'"
    end.join("\n")
  end

  private def command_flags : String
    Noir::CLI::Catalog.completable.flat_map do |(name, _)|
      Noir::Completions.flags_for(name).map do |flag|
        completion(flag, "-n '__fish_noir_command #{name}'")
      end
    end.join("\n")
  end

  private def flag_completions : String
    inspect_guard = "__fish_noir_command #{Noir::Completions::INSPECT_COMMANDS.join(" ")}"
    Noir::CLI::ScanFlags::FLAGS.map do |flag|
      if flag.long == "--format"
        inspect_format = Noir::Completions.format_flag(Noir::CLI::Catalog::INSPECT_FORMATS)
        completion(inspect_format, "-n '#{inspect_guard}'") + "\n" +
          completion(flag, "-n '__fish_noir_scan_context; and not #{inspect_guard}'")
      else
        completion(flag, SCAN_GUARD)
      end
    end.join("\n")
  end

  private def completion(flag : Noir::Completions::Flag, guard : String) : String
    String.build do |line|
      line << "complete -c noir " << guard << " " << short_forms(flag)
      line << "-l " << flag.long.lchop("--")
      line << " -d " << Noir::Completions.quote(flag.description)
      line << " -r" if requires_value?(flag)
      line << " -F" if flag.arg.file?
      line << " -f -a '" << flag.choice_list << "'" unless flag.choices.empty?
    end
  end

  # `-s b -s V ` — fish spells short forms without the leading dash.
  private def short_forms(flag : Noir::CLI::ScanFlags::Flag) : String
    flag.shorts.map { |short| "-s #{short.lchop('-')} " }.join
  end

  # `--ai-context` takes an optional value, so it must not be marked `-r`:
  # fish would then refuse to complete anything else until one is typed.
  private def requires_value?(flag : Noir::CLI::ScanFlags::Flag) : Bool
    flag.takes_value? && !flag.arg.optional_choice?
  end
end
