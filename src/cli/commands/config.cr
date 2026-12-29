require "colorize"
require "process"
require "../common"
require "../catalog"
require "../../config_initializer"
require "../../utils/home"

# `noir config <show|edit|init|path>`
#
# Managed resource: the user-level YAML configuration file.
module Noir::CLI::ConfigCommand
  ACTIONS = Noir::CLI::Catalog::CONFIG_ACTIONS

  # Parsed argv. Extracted from `run` (mirroring `CacheCommand.parse_argv`)
  # so the parsing rules stay unit-testable — `run` keeps the `exit`/`die`
  # side effects. `error` is recorded rather than raised so `run` can turn
  # it into a clean `Noir::CLI.die` line.
  record Parsed,
    action : String?,
    override_path : String?,
    help : Bool,
    error : String?

  def self.parse_argv(argv : Array(String)) : Parsed
    action = nil
    override_path = nil
    help = false
    error = nil
    rest = [] of String

    i = 0
    while i < argv.size
      a = argv[i]
      case a
      when "-h", "--help"
        help = true
      when "--no-color", "--no-spinner"
        # Global flags — the router consumes both before dispatching here.
        # Accepted (not rejected as unknown) so a direct `run` call and a
        # future router change both behave.
      when "--config-file"
        # Honor the global --config-file flag inside the subcommand so
        # `noir config show --config-file X` reads X, not the default path.
        #
        # A missing value used to fall through as `nil` and silently
        # resolve the DEFAULT path — so `noir config show --config-file`
        # printed a different file than the one the user asked to inspect,
        # and `edit` would have created it. Every other --config-file
        # consumer errors here; so does this one now.
        value = argv[i + 1]?
        if value.nil? || value.empty? || value.starts_with?("-")
          error ||= "--config-file requires an argument."
        else
          override_path = value
          i += 1
        end
      when .starts_with?("--config-file=")
        value = a.lchop("--config-file=")
        if value.empty?
          error ||= "--config-file requires an argument."
        else
          override_path = value
        end
      else
        if a.starts_with?("-")
          # An unknown flag used to be taken as a positional and then
          # dropped, so `noir config show --bogus` ran `show` and exited 0.
          error ||= "Unknown option: #{a}. Run `noir config --help`."
        elsif action.nil?
          action = a
        else
          rest << a
        end
      end
      i += 1
    end

    # Surplus positionals were dropped too: `noir config path init` quietly
    # ran only `path`. Surface them instead of guessing which was meant —
    # `cache` and `rules` already do.
    if error.nil? && !rest.empty?
      plural = rest.size > 1 ? "s" : ""
      error = "Unexpected argument#{plural}: #{rest.join(", ")}. `noir config` takes a single action."
    end

    Parsed.new(action: action, override_path: override_path, help: help, error: error)
  end

  def self.run(argv : Array(String))
    parsed = parse_argv(argv)

    if parsed.help
      print_help
      exit
    end

    if err = parsed.error
      Noir::CLI.die(err)
    end

    action = parsed.action
    if action.nil?
      print_help
      exit
    end

    override_path = parsed.override_path

    case action
    when "show" then show(override_path)
    when "edit" then edit(override_path)
    when "init"
      # `init` only ever creates the DEFAULT config file — it has no
      # override_path parameter (auto-scaffolding at a user-supplied
      # path would mask a typo). Passing --config-file here is a no-op,
      # so say so instead of silently ignoring it.
      if override_path && !override_path.empty?
        STDERR.puts "NOTE: `noir config init` always creates the default config file; --config-file #{override_path} is ignored.".colorize(:yellow)
      end
      init
    when "path" then puts config_path(override_path)
    else
      Noir::CLI.die("Unknown config action: #{action}. Valid: #{ACTIONS.join(", ")}.#{Noir::CLI.suggestion(action, ACTIONS)}")
    end
  end

  def self.print_help(io : IO = STDOUT)
    cyan = ->(s : String) { Noir::CLI.name(s) }
    green = ->(s : String) { Noir::CLI.section(s) }

    Noir::CLI::HelpText.print(io, <<-HELP)
      #{green.call("USAGE:")}
        noir config <action>

      #{green.call("ACTIONS:")}
        #{cyan.call("show")}                   Print the contents of the active config file
        #{cyan.call("edit")}                   Open the config file in $VISUAL / $EDITOR
        #{cyan.call("init")}                   Create the default config file (idempotent)
        #{cyan.call("path")}                   Print the resolved config file path

      #{green.call("OPTIONS:")}
        #{cyan.call("--config-file PATH")}     Operate on PATH instead of the default config file.
                               Applies to show, edit, and path; init always
                               creates the default file and ignores this flag.

      The config directory is controlled by NOIR_HOME (defaults to
      $HOME/.config/noir on Unix and %APPDATA%\\noir on Windows).

      `edit` resolves the editor in the order $VISUAL, $EDITOR, then a
      platform default (vi on Unix, notepad on Windows). The config
      file is created first if it does not yet exist.
      HELP
  end

  # Share the read-only path with doctor. Each caller decides how to
  # report an I/O error, and neither should initialize missing files.
  def self.read_config_file(path : String) : String
    File.read(path)
  end

  def self.show(override_path : String? = nil)
    path = config_path(override_path)

    if override_path && !override_path.empty?
      # A custom --config-file is validated the way the scan path does:
      # a missing file or a directory is a user error. Crucially, don't
      # print the `noir config init` hint here — init only ever creates
      # the DEFAULT config, so following that advice can't fix a custom
      # path. Reading a directory would also crash `File.read` with a
      # raw backtrace, so reject it explicitly.
      Noir::CLI.die("Config file does not exist: #{path}") unless File.exists?(path)
    elsif !File.exists?(path)
      Noir::CLI.die("Config file does not exist: #{path}\nRun `noir config init` to create it.")
    end
    die_if_directory(path, override_path)

    content = begin
      read_config_file(path)
    rescue ex : IO::Error
      Noir::CLI.die("Cannot read config file #{path}: #{ex.os_error.try(&.message) || ex.message}")
    end
    puts content
    warn_about_legacy_keys(content)
  end

  # Emit a stderr hint when v0 deliver/probe keys are present in the
  # config file. The keys keep working (the migration runs at scan
  # time), but a user running `noir config show` to verify their
  # settings would otherwise see the raw v0 names and wonder why the
  # v1 documentation doesn't match what's on disk.
  def self.warn_about_legacy_keys(content : String, io : IO = STDERR)
    legacy_keys = detect_legacy_keys(content)
    return if legacy_keys.empty?

    io.puts ""
    io.puts "NOTE: v0 keys detected in this config file. They still work — noir auto-migrates them at load time — but the canonical v1 names are:".colorize(:yellow)
    legacy_keys.each do |old_key, new_key|
      io.puts "  #{old_key}  ->  #{new_key}".colorize(:yellow)
    end
  end

  # Pure helper — given a config file's body, returns the v0 keys
  # present in it as `{old_key => v1_key}`. Pulled out so the
  # detection rule can be exercised without going through STDERR.
  def self.detect_legacy_keys(content : String) : Hash(String, String)
    # Regexes skip PCRE2's UTF check, so invalid bytes would raise.
    content = content.scrub unless content.valid_encoding?
    # Match all keys in one pass. Leading whitespace must stay on this
    # line or a run of blank lines is scanned again from every newline.
    keys = ConfigInitializer::LEGACY_CONFIG_KEY_MAP
    names = keys.keys.join("|") { |key| Regex.escape(key) }
    found = Set(String).new
    content.scan(/^[^\S\n]*(#{names})\s*:/m) do |match|
      found << match[1]
      break if found.size == keys.size
    end
    # Keep the warning order stable even when the file reorders keys.
    keys.select { |key, _| found.includes?(key) }
  end

  def self.init
    config_init = ConfigInitializer.new
    path = config_path
    die_if_directory(path)
    if File.exists?(path)
      puts "Config file already exists at: #{path}"
      return
    end

    config_init.setup
    if File.exists?(path)
      puts "Created config file at: #{path}"
    else
      Noir::CLI.die("Failed to create config file at #{path}.")
    end
  end

  def self.edit(override_path : String? = nil)
    path = config_path(override_path)

    # A directory at the config path would otherwise be handed straight to
    # the editor (or crash on the create path). Reject it up front,
    # matching `show` and the scan-path validator.
    die_if_directory(path, override_path)

    # `edit` launches an interactive terminal editor. In a non-interactive
    # context (CI, piped stdin, background job) that editor would block
    # forever waiting for input that never arrives, hanging the pipeline.
    # Fail fast with a useful pointer instead.
    unless STDIN.tty?
      Noir::CLI.die("`noir config edit` needs an interactive terminal. Edit #{path} directly, or use `noir config show`.")
    end

    # Ensure the file exists before launching the editor so users always
    # land on something well-formed rather than a brand-new empty buffer. Only
    # the default path is auto-created (via ConfigInitializer); a custom
    # --config-file that doesn't exist is an error, not a place to scaffold.
    unless File.exists?(path)
      if override_path && !override_path.empty?
        Noir::CLI.die("Config file does not exist: #{path}")
      end
      ConfigInitializer.new.setup
      if File.exists?(path)
        STDERR.puts "Created default config at #{path}"
      else
        Noir::CLI.die("Failed to create config file at #{path}.")
      end
    end

    if error = launch_editor(pick_editor, path)
      Noir::CLI.die(error)
    end
  end

  # Runs `editor` on `path`; returns nil on success or the one-line error to
  # die with. Split out of `edit` (which needs a TTY) so specs can reach it.
  #
  # The editor string is split into argv WITHOUT a shell so a poisoned
  # $EDITOR/$VISUAL can't inject commands: `EDITOR="rm -rf /; vi"` used to
  # run under `shell: true` and execute `rm -rf /`. Parsing to argv means
  # metacharacters (`;`, `|`, `$()`) are passed literally, never evaluated,
  # while still supporting editors carrying flags (e.g. `code --wait`).
  def self.launch_editor(editor : String, path : String) : String?
    editor_argv = Process.parse_arguments(editor)
    return "No editor configured. Set $VISUAL or $EDITOR (or install vi)." if editor_argv.empty?
    command = editor_argv.first
    unless Process.find_executable(command)
      return "Editor '#{command}' could not be started: command not found. Set $VISUAL or $EDITOR."
    end

    status = Process.run(
      command,
      args: editor_argv[1..] + [path],
      input: Process::Redirect::Inherit,
      output: Process::Redirect::Inherit,
      error: Process::Redirect::Inherit,
    )
    "Editor '#{editor}' exited with status #{status.exit_code? || status}." unless status.success?
  rescue ex : ArgumentError
    "Cannot parse editor command '#{editor}': #{ex.message}"
  rescue ex : IO::Error
    # Found on PATH but not runnable, e.g. a script whose interpreter is gone.
    "Editor '#{editor}' could not be started: #{ex.os_error.try(&.message) || ex.message}"
  end

  # `File.exists?` is true for a directory, so without this `show` crashed
  # in `File.read` and `init` claimed the file already existed.
  private def self.die_if_directory(path : String, override_path : String? = nil)
    return unless File.directory?(path)
    if override_path && !override_path.empty?
      Noir::CLI.die("--config-file is not a file: #{path}")
    end
    Noir::CLI.die("Config path is a directory, not a file: #{path}")
  end

  # `home: true` for the same reason `Noir::Home.path` uses it: a leading
  # `~` only gets expanded by an interactive shell, and `--config-file`
  # values routinely arrive from places that never do — the `=` form
  # (`--config-file=~/x.yaml`) is not tilde-expanded by most shells, and
  # Docker/systemd/CI wrappers don't expand at all. Without it the path
  # resolved to a literal `~` directory under the cwd.
  def self.config_path(override : String? = nil) : String
    return File.expand_path(override, home: true) if override && !override.empty?
    File.expand_path(File.join(Noir::Home.path, "config.yaml"))
  end

  # Resolution order: $VISUAL, $EDITOR, then a platform default.
  # Empty/whitespace values are treated as unset so a stray empty
  # `EDITOR=` doesn't trap `edit` into running an empty command.
  # Public for unit-test reach.
  def self.pick_editor : String
    visual = ENV["VISUAL"]?
    return visual unless visual.nil? || visual.empty?

    editor = ENV["EDITOR"]?
    return editor unless editor.nil? || editor.empty?

    default_editor
  end

  def self.default_editor : String
    {% if flag?(:windows) %}
      "notepad"
    {% else %}
      "vi"
    {% end %}
  end
end
