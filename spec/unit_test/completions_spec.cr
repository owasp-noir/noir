require "../spec_helper"
require "../../src/completions"

describe "Completion Script Generation" do
  it "keeps value options unique and in catalog order for Bash and Fish" do
    names = Noir::CLI::Catalog.completable.flat_map do |(name, _)|
      Noir::Completions.flags_for(name).select(&.takes_value?).flat_map(&.names)
    end.uniq!
    Noir::Completions::Bash.script.should contain("#{names.join("|")})")
    Noir::Completions::Fish.script.should contain("case #{names.join(" ")}\n")
  end

  it "has a Noir::Completions::Zsh.script method" do
    Noir::Completions::Zsh.script.size.should be > 0
  end

  it "has a Noir::Completions::Bash.script method" do
    Noir::Completions::Bash.script.size.should be > 0
  end

  it "has a Noir::Completions::Fish.script method" do
    Noir::Completions::Fish.script.size.should be > 0
  end

  it "has a Noir::Completions::Elvish.script method" do
    Noir::Completions::Elvish.script.size.should be > 0
  end

  it "offers the diff gate categories for --fail-on" do
    flag = Noir::CLI::ScanFlags::FLAGS.find! { |entry| entry.long == "--fail-on" }
    flag.choices.should contain("breaking")
    Noir::Completions::Bash.script.should contain(flag.choice_list)
    Noir::Completions::Zsh.script.should contain(flag.choice_list)
  end

  describe "Zsh completion" do
    it "includes all output formats" do
      script = Noir::Completions::Zsh.script
      script.should contain("sarif")
      script.should contain("html")
      script.should contain("postman")
      script.should contain("powershell")
      script.should contain("mermaid")
      script.should contain("toml")
    end

    it "includes passive scan options" do
      script = Noir::Completions::Zsh.script
      script.should contain("--passive-scan-severity")
      script.should contain("--passive-scan-auto-update")
      script.should contain("--passive-scan-no-update-check")
    end

    it "includes cache options" do
      script = Noir::Completions::Zsh.script
      script.should contain("--cache-disable")
      script.should contain("--cache-clear")
    end

    it "includes technology options" do
      script = Noir::Completions::Zsh.script
      script.should contain("--only-techs")
    end

    it "bundles long forms as aliases of short forms" do
      script = Noir::Completions::Zsh.script
      # zsh spec form: '(-X --long)'{-X,--long}'[...]'
      script.should contain("(-b --base-path)")
      script.should contain("(-u --url)")
      script.should contain("(-f --format)")
      script.should contain("(-o --output)")
      script.should contain("(-P --passive-scan)")
      script.should contain("(-T --use-all-taggers)")
      script.should contain("(-t --techs)")
      script.should contain("(-d --debug)")
      script.should contain("(-v -V --version)")
      script.should contain("(-h --help)")
    end

    it "includes set-pvalue variants" do
      script = Noir::Completions::Zsh.script
      %w[
        --set-pvalue
        --set-pvalue-header --set-pvalue-cookie --set-pvalue-query
        --set-pvalue-form --set-pvalue-json --set-pvalue-path
      ].each { |flag| script.should contain(flag) }
    end

    it "completes `noir help <cmd>` with subcommand list" do
      script = Noir::Completions::Zsh.script
      script.should contain("1:command:_describe -t commands command commands")
    end
  end

  describe "Bash completion" do
    it "includes all output formats" do
      script = Noir::Completions::Bash.script
      script.should contain("sarif")
      script.should contain("html")
      script.should contain("postman")
      script.should contain("powershell")
      script.should contain("mermaid")
      script.should contain("toml")
    end

    it "includes passive scan options" do
      script = Noir::Completions::Bash.script
      script.should contain("--passive-scan-severity")
      script.should contain("--passive-scan-auto-update")
      script.should contain("--passive-scan-no-update-check")
    end

    it "includes cache options" do
      script = Noir::Completions::Bash.script
      script.should contain("--cache-disable")
      script.should contain("--cache-clear")
    end

    it "includes passive-scan-severity completion values" do
      script = Noir::Completions::Bash.script
      script.should contain("critical high medium low")
    end

    it "includes technology options" do
      script = Noir::Completions::Bash.script
      script.should contain("--only-techs")
    end

    it "covers long-form flags in the prev case (file/value completion)" do
      script = Noir::Completions::Bash.script
      # File-completion branch
      script.should contain("--base-path")
      script.should contain("--url")
      script.should contain("--output")
      script.should contain("--passive-scan-path")
      # Value-only branch (no file fallback)
      script.should contain("--exclude-codes")
      script.should contain("--exclude-path")
      script.should contain("--ai-agent-max-steps")
      script.should contain("--ai-max-token")
      script.should contain("--concurrency")
      script.should contain("--set-pvalue-header")
      script.should contain("--set-pvalue-path")
    end

    it "completes `noir help <cmd>` with subcommand list" do
      script = Noir::Completions::Bash.script
      script.should contain("help)")
      script.should contain("compgen -W \"${commands}\"")
    end
  end

  describe "Fish completion" do
    # Fish completions register long flags with `-l name` (without the
    # leading --), so the substring assertions use that bare form.
    it "includes passive scan options" do
      script = Noir::Completions::Fish.script
      script.should contain("-l passive-scan-severity")
      script.should contain("-l passive-scan-auto-update")
      script.should contain("-l passive-scan-no-update-check")
    end

    it "includes cache options" do
      script = Noir::Completions::Fish.script
      script.should contain("-l cache-disable")
      script.should contain("-l cache-clear")
    end

    it "includes technology options" do
      script = Noir::Completions::Fish.script
      script.should contain("-l only-techs")
    end

    it "registers set-pvalue variants" do
      script = Noir::Completions::Fish.script
      %w[
        set-pvalue set-pvalue-header set-pvalue-cookie set-pvalue-query
        set-pvalue-form set-pvalue-json set-pvalue-path
      ].each { |flag| script.should contain("-l #{flag}") }
    end

    it "registers legacy include-* flags and status/exclude codes" do
      script = Noir::Completions::Fish.script
      script.should contain("-l include-path")
      script.should contain("-l include-techs")
      script.should contain("-l include-callee")
      script.should contain("-l status-codes")
      script.should contain("-l exclude-codes")
    end

    it "registers AI agent flags" do
      script = Noir::Completions::Fish.script
      script.should contain("-l ai-agent")
      script.should contain("-l ai-agent-max-steps")
      script.should contain("-l ai-native-tools-allowlist")
      script.should contain("-l ai-max-token")
    end
  end

  describe "v1 subcommand awareness" do
    it "zsh completion lists every top-level subcommand" do
      script = Noir::Completions::Zsh.script
      Noir::CLI::Catalog::NAMES.each do |verb|
        script.should contain(verb)
      end
    end

    it "bash completion lists every top-level subcommand" do
      script = Noir::Completions::Bash.script
      script.should contain(Noir::CLI::Catalog::NAMES.join(" "))
    end

    it "fish completion registers each top-level subcommand" do
      script = Noir::Completions::Fish.script
      Noir::CLI::Catalog::NAMES.each do |verb|
        script.should contain("-a #{verb}")
      end
    end

    it "elvish completion registers the noir arg-completer with every verb" do
      script = Noir::Completions::Elvish.script
      # Wires into the Elvish completion API
      script.should contain("edit:completion:arg-completer[noir]")
      # Lists each v1 verb as a candidate
      script.should contain("[#{Noir::CLI::Catalog::NAMES.join(" ")}]")
      # Falls back to file completion when the user starts typing a scan path
      script.should contain("edit:complete-filename")
    end
  end

  describe "Elvish completion shells/actions" do
    it "lists every supported shell, including elvish itself" do
      script = Noir::Completions::Elvish.script
      %w[zsh bash fish elvish].each { |shell| script.should contain(shell) }
    end

    it "exposes config edit as a sub-action" do
      script = Noir::Completions::Elvish.script
      script.should contain("[show edit init path]")
    end

    it "includes set-pvalue variants in scan-flags" do
      script = Noir::Completions::Elvish.script
      %w[
        --set-pvalue
        --set-pvalue-header --set-pvalue-cookie --set-pvalue-query
        --set-pvalue-form --set-pvalue-json --set-pvalue-path
        --include-path --include-techs --include-callee
      ].each { |flag| script.should contain(flag) }
    end

    it "handles v0 bare-flag invocations (verb starting with -)" do
      script = Noir::Completions::Elvish.script
      # The arg-completer must accept a leading flag as implicit scan
      script.should contain("str:has-prefix $verb -")
    end
  end

  # Regressions for the shell-completion exploration (bash/zsh/fish/elvish
  # driven through real shells). Each of these was a blind spot the older
  # "does the string contain flag X" specs did not cover.
  describe "exploration fixes" do
    it "exposes --tls-skip-verify in every shell (matches `noir scan --help`)" do
      Noir::Completions::Zsh.script.should contain("--tls-skip-verify")
      Noir::Completions::Bash.script.should contain("--tls-skip-verify")
      Noir::Completions::Fish.script.should contain("-l tls-skip-verify")
      Noir::Completions::Elvish.script.should contain("--tls-skip-verify")
    end

    # Asserted against the vocabulary itself, not a copy of it: the
    # hand-written completion strings this replaced had been missing
    # `sources` since the bucket was added, and a literal expectation here
    # agreed with them instead of catching it.
    it "offers every documented --ai-context bucket, including all" do
      buckets = NoirAIContext::ACCEPTED_FEATURES.join(" ")
      Noir::Completions::Zsh.script.should contain(buckets)
      Noir::Completions::Bash.script.should contain(buckets)
      Noir::Completions::Fish.script.should contain(buckets)
    end

    it "zsh completes scan positional paths (base paths)" do
      # The scan _arguments block must accept `*` positionals as files.
      Noir::Completions::Zsh.script.should contain("'*:path:_files'")
    end

    it "bash falls back to filesystem completion for non-flag scan args" do
      script = Noir::Completions::Bash.script
      # A leading '-' means a flag; otherwise complete files/dirs.
      script.should contain("if [[ ${cur} == -* ]]; then")
      script.should contain("compgen -f -- \"${cur}\"")
    end

    it "bash completes --flag=value (equals) forms for enum flags" do
      script = Noir::Completions::Bash.script
      script.should contain("if [[ ${prev} == \"=\" ]]; then")
      script.should contain("${COMP_WORDS[COMP_CWORD-2]}")
    end

    it "isolates management flags and format choices in Bash" do
      script = Noir::Completions::Bash.script
      script.should contain(%(actions="info clear purge"))
      script.should contain(%(compgen -W "text json yaml"))
      script.should contain(%(opts="--no-color --no-spinner -h --help --verbose"))
    end

    it "fish guards scan flags so they don't leak into subcommands" do
      script = Noir::Completions::Fish.script
      script.should contain("function __fish_noir_scan_context")
      script.should contain("-n __fish_noir_scan_context")
    end

    it "fish completes `noir help <cmd>` with the subcommand list" do
      Noir::Completions::Fish.script.should contain(
        "-n '__fish_noir_using_command help' -a '#{Noir::CLI::Catalog::NAMES.join(" ")}'")
    end
  end
end

# Check actual candidates where a shell is available. No installed Noir
# binary, user startup files or shell-specific completion plugins needed.
private def run_completion_shell(shell : String, args : Array(String), script : String) : Array(String)
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  status = Process.run(shell, args, input: IO::Memory.new(script.gsub("\r\n", "\n")), output: stdout, error: stderr)
  stderr.to_s.should be_empty
  status.success?.should be_true, "#{shell} exited with #{status.exit_code}, stdout was #{stdout.to_s.inspect}"
  stdout.to_s.lines
end

# CreateProcess can resolve bare bash.exe to the System32 WSL launcher
# even when the runner itself uses Git Bash. Pass an absolute path.
private def completion_bash : String?
  {% if flag?(:windows) %}
    if program_files = ENV["ProgramFiles"]?
      git_bash = File.join(program_files, "Git", "bin", "bash.exe")
      return git_bash if File.file?(git_bash)
    end
  {% end %}
  Process.find_executable("bash")
end

describe "Shell completion behavior" do
  if bash = completion_bash
    it "handles globals, values, spaced paths and already supplied actions in Bash" do
      script = Noir::Completions::Bash.script + "\n" + <<-BASH
        compgen() {
          if [[ $1 == -f ]]; then echo 'path with spaces'; else builtin compgen "$@"; fi
        }
        candidates() {
          COMP_WORDS=(noir "$@")
          COMP_CWORD=$#
          _noir_completions
          echo "[${COMPREPLY[*]}]"
        }
        candidates --no-color --no-spinner li
        candidates --no-color list form
        candidates list -f json ta
        candidates list formats --format = ""
        candidates list formats --format =
        candidates config show --config-f
        candidates cache clear --form
        candidates completion bash z
        candidates version --ver
        candidates --no-sp
        candidates query --format ""
        candidates config --config-file "path with"
        [[ ${#COMPREPLY[@]} == 1 ]] || exit 1
        candidates explain --for
        candidates explain --format ""
        candidates explain config --for
        candidates doctor --form
        BASH
      run_completion_shell(bash, %w[--noprofile --norc -s], script).should eq([
        "[list]", "[formats]", "[taggers]", "[text json yaml]", "[text json yaml]", "[--config-file]",
        "[]", "[]", "[--verbose]", "[--no-spinner]", "[jsonl json text]", "[path with spaces]",
        "[--format]", "[]", "[]", "[]",
      ])
    end
  end

  if fish = Process.find_executable("fish")
    it "offers only the remaining actions and accepted formats in Fish" do
      script = Noir::Completions::Fish.script + "\n" + <<-'FISH'
        for line in 'noir --no-color li' 'noir list --no-color form' 'noir list -f json ta' \
                    'noir list --format ' 'noir version --ver' 'noir cache clear --form' \
                    'noir completion bash z' 'noir query --format ' 'noir explain --for' \
                    'noir explain --format ' 'noir explain config --for' 'noir doctor --form'
            set -l items (complete -C "$line" | string replace -r '\t.*' '')
            echo "[$items]"
        end
        FISH
      run_completion_shell(fish, ["--no-config"], script).should eq([
        "[list]", "[formats]", "[taggers]", "[json text yaml]", "[--verbose]", "[]", "[]", "[json jsonl text]",
        "[--format]", "[]", "[]", "[]",
      ])
    end
  end

  if zsh = Process.find_executable("zsh")
    it "dispatches Zsh's first autoload call and strips leading global flags" do
      script = "function _noir {\n" + Noir::Completions::Zsh.script + "\n}\n" + <<-ZSH
        _arguments() { print -rl -- "$@" }
        words=(noir --no-color --no-spinner list formats --format '')
        CURRENT=7
        _noir
        ZSH
      specs = run_completion_shell(zsh, ["-f"], script)
      specs.should contain("1:list:(techs taggers formats)")
      specs.join.should contain("--format=[Output format]:format:(text json yaml)")
      specs.join.should_not contain("--output")
    end
  end
end

describe "Noir::Completions.flags_for" do
  it "offers only the common switches on cache" do
    longs = Noir::Completions.flags_for("cache").map(&.long)

    longs.should contain("--help")
    longs.should contain("--no-color")
    longs.should contain("--no-spinner")
    longs.should_not contain("--format")
    longs.should_not contain("--config-file")
  end

  it "offers --tagger-rules and a -f/--format choice of text, json and yaml on list" do
    flags = Noir::Completions.flags_for("list")

    flags.map(&.long).should contain("--tagger-rules")
    format = flags.find! { |flag| flag.long == "--format" }
    format.shorts.should eq(["-f"])
    format.choices.sort.should eq(["json", "text", "yaml"])
  end

  it "offers --config-file with a value on config" do
    config_file = Noir::Completions.flags_for("config").find! { |flag| flag.long == "--config-file" }

    config_file.takes_value?.should be_true
  end

  it "offers --debug and -v/--verbose on rules" do
    flags = Noir::Completions.flags_for("rules")

    flags.map(&.long).should contain("--debug")
    flags.find! { |flag| flag.long == "--verbose" }.shorts.should eq(["-v"])
  end

  it "offers --verbose without -v and no --debug on version" do
    flags = Noir::Completions.flags_for("version")

    flags.find! { |flag| flag.long == "--verbose" }.shorts.should be_empty
    flags.map(&.long).should_not contain("--debug")
  end
end
