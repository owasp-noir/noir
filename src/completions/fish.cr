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
    commands = Noir::Completions.commands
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
                  case #{Noir::Completions.action_value_flags(commands).join(" ")}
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
          not __fish_noir_command #{commands.join(" ", &.name)}
      end

      # Suppress file fallback after a management command's action.
      complete -c noir -f -n 'not __fish_noir_scan_context'
      complete -c noir -F -n '__fish_noir_command check'
      complete -c noir -F -n '__fish_noir_command compare'
      complete -c noir -F -n '__fish_noir_command diff'

      # Top-level subcommands
      #{command_completions}

      # Sub-actions per command
      #{action_completions(commands)}

      #{command_flags(commands)}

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

  private def action_completions(commands : Array(Noir::Completions::Command)) : String
    commands.reject(&.actions.empty?).join("\n") do |command|
      "complete -c noir -f -n '__fish_noir_using_command #{command.name}' -a '#{command.actions.join(" ")}'"
    end
  end

  private def command_flags(commands : Array(Noir::Completions::Command)) : String
    String.build do |io|
      commands.join(io, '\n') do |command, body|
        guard = "-n '__fish_noir_command #{command.name}'"
        command.flags.join(body, '\n') { |flag, line| completion(line, flag, guard) }
      end
    end
  end

  private def flag_completions : String
    inspect_guard = "__fish_noir_command #{Noir::Completions::INSPECT_COMMANDS.join(" ")}"
    String.build do |io|
      Noir::CLI::ScanFlags::FLAGS.join(io, '\n') do |flag, line|
        if flag.long == "--format"
          inspect_format = Noir::Completions.format_flag(Noir::CLI::Catalog::INSPECT_FORMATS)
          completion(line, inspect_format, "-n '#{inspect_guard}'")
          line << '\n'
          completion(line, flag, "-n '__fish_noir_scan_context; and not #{inspect_guard}'")
        else
          completion(line, flag, SCAN_GUARD)
        end
      end
    end
  end

  private def completion(line : IO, flag : Noir::Completions::Flag, guard : String) : Nil
    line << "complete -c noir " << guard << ' '
    flag.shorts.each { |short| line << "-s " << short.lchop('-') << ' ' }
    line << "-l " << flag.long.lchop("--")
    line << " -d " << Noir::Completions.quote(flag.description)
    line << " -r" if requires_value?(flag)
    line << " -F" if flag.arg.file?
    line << " -f -a '" << flag.choice_list << "'" unless flag.choices.empty?
  end

  # `--ai-context` takes an optional value, so it must not be marked `-r`:
  # fish would then refuse to complete anything else until one is typed.
  private def requires_value?(flag : Noir::CLI::ScanFlags::Flag) : Bool
    flag.takes_value? && !flag.arg.optional_choice?
  end
end
