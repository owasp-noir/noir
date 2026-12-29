require "../../spec_helper"
require "../../../src/cli/commands/config"

# Each spec snapshots the relevant env vars and restores them on the
# way out so concurrent / later specs see a clean slate.
private def with_editor_env(visual : String? = nil, editor : String? = nil, &)
  saved_visual = ENV["VISUAL"]?
  saved_editor = ENV["EDITOR"]?
  if v = visual
    ENV["VISUAL"] = v
  else
    ENV.delete("VISUAL")
  end
  if e = editor
    ENV["EDITOR"] = e
  else
    ENV.delete("EDITOR")
  end

  yield
ensure
  if v = saved_visual
    ENV["VISUAL"] = v
  else
    ENV.delete("VISUAL")
  end
  if e = saved_editor
    ENV["EDITOR"] = e
  else
    ENV.delete("EDITOR")
  end
end

describe "Noir::CLI::ConfigCommand.pick_editor" do
  it "prefers $VISUAL when both are set" do
    with_editor_env(visual: "code --wait", editor: "vim") do
      Noir::CLI::ConfigCommand.pick_editor.should eq("code --wait")
    end
  end

  it "falls back to $EDITOR when $VISUAL is unset" do
    with_editor_env(visual: nil, editor: "nano") do
      Noir::CLI::ConfigCommand.pick_editor.should eq("nano")
    end
  end

  it "treats an empty $VISUAL as unset and falls back to $EDITOR" do
    with_editor_env(visual: "", editor: "nano") do
      Noir::CLI::ConfigCommand.pick_editor.should eq("nano")
    end
  end

  it "treats an empty $EDITOR as unset and falls back to the platform default" do
    with_editor_env(visual: "", editor: "") do
      Noir::CLI::ConfigCommand.pick_editor.should eq(Noir::CLI::ConfigCommand.default_editor)
    end
  end

  it "uses the platform default when neither env var is set" do
    with_editor_env(visual: nil, editor: nil) do
      Noir::CLI::ConfigCommand.pick_editor.should eq(Noir::CLI::ConfigCommand.default_editor)
    end
  end
end

describe "Noir::CLI::ConfigCommand.default_editor" do
  it "returns a non-empty editor command for the host platform" do
    Noir::CLI::ConfigCommand.default_editor.should_not be_empty
  end

  it "matches the platform — vi on Unix, notepad on Windows" do
    {% if flag?(:windows) %}
      Noir::CLI::ConfigCommand.default_editor.should eq("notepad")
    {% else %}
      Noir::CLI::ConfigCommand.default_editor.should eq("vi")
    {% end %}
  end
end

describe "Noir::CLI::ConfigCommand.parse_argv" do
  it "captures the action" do
    parsed = Noir::CLI::ConfigCommand.parse_argv(["show"])
    parsed.action.should eq("show")
    parsed.override_path.should be_nil
    parsed.help.should be_false
    parsed.error.should be_nil
  end

  it "captures --config-file in both the spaced and `=` forms" do
    Noir::CLI::ConfigCommand.parse_argv(["show", "--config-file", "/tmp/a.yaml"])
      .override_path.should eq("/tmp/a.yaml")
    Noir::CLI::ConfigCommand.parse_argv(["show", "--config-file=/tmp/a.yaml"])
      .override_path.should eq("/tmp/a.yaml")
  end

  it "does not swallow the action that follows --config-file's value" do
    parsed = Noir::CLI::ConfigCommand.parse_argv(["--config-file", "/tmp/a.yaml", "show"])
    parsed.action.should eq("show")
    parsed.override_path.should eq("/tmp/a.yaml")
    parsed.error.should be_nil
  end

  it "errors when --config-file has no value" do
    # `nil` used to fall through to the DEFAULT config path, so
    # `noir config show --config-file` printed a different file than the
    # one the user asked to inspect — and `edit` would have created it.
    Noir::CLI::ConfigCommand.parse_argv(["show", "--config-file"])
      .error.should eq("--config-file requires an argument.")
    Noir::CLI::ConfigCommand.parse_argv(["show", "--config-file="])
      .error.should eq("--config-file requires an argument.")
    Noir::CLI::ConfigCommand.parse_argv(["--config-file", "--no-color", "show"])
      .error.should eq("--config-file requires an argument.")
  end

  it "leaves override_path nil when --config-file is malformed" do
    Noir::CLI::ConfigCommand.parse_argv(["show", "--config-file"])
      .override_path.should be_nil
  end

  it "rejects a surplus positional instead of dropping it" do
    # `noir config path init` used to run `path` and exit 0, so a typo
    # ran a different command than the one typed.
    parsed = Noir::CLI::ConfigCommand.parse_argv(["path", "init"])
    parsed.action.should eq("path")
    parsed.error.should eq("Unexpected argument: init. `noir config` takes a single action.")
  end

  it "pluralizes and lists every surplus positional" do
    Noir::CLI::ConfigCommand.parse_argv(["path", "init", "show"])
      .error.should eq("Unexpected arguments: init, show. `noir config` takes a single action.")
  end

  it "rejects an unknown flag instead of ignoring it" do
    Noir::CLI::ConfigCommand.parse_argv(["show", "--bogus-flag"])
      .error.should eq("Unknown option: --bogus-flag. Run `noir config --help`.")
  end

  it "accepts the router's global flags" do
    parsed = Noir::CLI::ConfigCommand.parse_argv(["--no-color", "show", "--no-spinner"])
    parsed.action.should eq("show")
    parsed.error.should be_nil
  end

  it "flags -h / --help anywhere in argv" do
    Noir::CLI::ConfigCommand.parse_argv(["-h"]).help.should be_true
    Noir::CLI::ConfigCommand.parse_argv(["show", "--help"]).help.should be_true
  end
end

describe "Noir::CLI::ConfigCommand.config_path" do
  it "expands a leading ~ in --config-file" do
    # Most shells do not expand a tilde after `=`, and Docker/systemd
    # wrappers never expand one — pre-fix this resolved to a literal `~`
    # directory under the cwd.
    expected = File.join(Path.home.to_s, "nope.yaml")
    Noir::CLI::ConfigCommand.config_path("~/nope.yaml").should eq(expected)
  end

  it "leaves an absolute --config-file path alone" do
    path = File.join(Dir.tempdir, "noir-test.yaml")
    Noir::CLI::ConfigCommand.config_path(path).should eq(path)
  end

  it "resolves under NOIR_HOME when set" do
    saved = ENV["NOIR_HOME"]?
    noir_home = File.join(Dir.tempdir, "noir-test-home")
    ENV["NOIR_HOME"] = noir_home
    begin
      Noir::CLI::ConfigCommand.config_path.should eq(File.join(noir_home, "config.yaml"))
    ensure
      if s = saved
        ENV["NOIR_HOME"] = s
      else
        ENV.delete("NOIR_HOME")
      end
    end
  end
end

describe "Noir::CLI::ConfigCommand::ACTIONS" do
  it "lists every public action exactly once" do
    Noir::CLI::ConfigCommand::ACTIONS.should eq(%w[show edit init path])
  end
end

describe "Noir::CLI::ConfigCommand.detect_legacy_keys" do
  it "lists repeated and indented keys once in migration order across blank lines" do
    body = "\tuse_matchers : x\r\n" + "\r\n" * 1_000 +
           "   send_es: yes\nsend_es: no\nsend_req_extra: ignored\nsend_req: yes"
    Noir::CLI::ConfigCommand.detect_legacy_keys(body).keys.should eq(%w[send_req send_es use_matchers])
  end

  # `noir config show` reads the file from disk and prints it
  # verbatim. v0 configs still load because the migration runs at
  # parse time, but the surface text on stdout still shows v0
  # names — which is confusing if the user is verifying their
  # config against the v1 docs. The detector + stderr note bridges
  # the gap.

  it "returns an empty hash for a v1-only config" do
    body = <<-YAML
      probe: yes
      probe_via: "http://localhost:8080"
      probe_header:
        - "Authorization: Bearer t"
      YAML
    Noir::CLI::ConfigCommand.detect_legacy_keys(body).empty?.should be_true
  end

  it "finds a single v0 key" do
    found = Noir::CLI::ConfigCommand.detect_legacy_keys("send_req: yes\n")
    found.should eq({"send_req" => "probe"})
  end

  it "finds every v0 deliver key when all are present" do
    body = <<-YAML
      send_req: yes
      send_proxy: "http://b:8080"
      send_es: "http://es:9200"
      send_with_headers:
        - "X-T: 1"
      use_matchers:
        - "/api"
      use_filters:
        - "/admin"
      YAML
    found = Noir::CLI::ConfigCommand.detect_legacy_keys(body)
    found.keys.sort!.should eq(%w[send_es send_proxy send_req send_with_headers use_filters use_matchers])
    found["send_req"].should eq("probe")
    found["send_with_headers"].should eq("probe_header")
    found["use_matchers"].should eq("probe_match")
    found["use_filters"].should eq("probe_skip")
  end

  it "does not match v0 names that appear inside comments or strings" do
    # A user might have `# send_req: deprecated` in a comment, or
    # a comment line that names the key. The detector matches keys
    # at the start of a line (allowing leading whitespace for
    # nested-mapping cases), so a `#`-prefixed line shouldn't fire.
    body = <<-YAML
      # send_req: turn this on once we have a target URL
      probe: false
      YAML
    Noir::CLI::ConfigCommand.detect_legacy_keys(body).empty?.should be_true
  end

  it "survives a body that is not valid UTF-8" do
    body = "send_req: yes\nbase: \"#{String.new(Bytes[0xff, 0xfe])}\"\n"
    Noir::CLI::ConfigCommand.detect_legacy_keys(body).should eq({"send_req" => "probe"})
  end
end

describe "Noir::CLI::ConfigCommand.launch_editor" do
  it "reports an unparsable editor command" do
    Noir::CLI::ConfigCommand.launch_editor(%(vi "), "x.yaml").to_s.should contain("Cannot parse editor command")
  end

  it "reports an editor that is not on PATH" do
    Noir::CLI::ConfigCommand.launch_editor("/no/such/ed", "x.yaml").to_s.should contain("command not found")
  end

  {% unless flag?(:windows) %}
    it "reports an editor that exists but cannot be executed" do
      # Executable, so find_executable passes, but its interpreter is gone.
      editor = File.tempname("noir-spec-editor")
      File.write(editor, "#!/no/such/interp\n")
      File.chmod(editor, 0o755)
      begin
        Noir::CLI::ConfigCommand.launch_editor(editor, "x.yaml").to_s.should contain("could not be started")
      ensure
        File.delete(editor)
      end
    end
  {% end %}
end
