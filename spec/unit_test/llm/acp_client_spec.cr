require "spec"
require "file_utils"
require "../../../src/llm/acp/client"
require "../../../src/llm/adapter"

{% if flag?(:windows) %}
  private class ACPClientWithAgentDirectory < LLM::ACPClient
    def initialize(cwd : String)
      super("acp:codex", "codex")
      @agent_cwd = cwd
    end
  end
{% end %}

{% unless flag?(:windows) %}
  private def with_acp_process_workspace(& : String ->)
    previous = ENV["NOIR_ACP_ALLOW_CUSTOM_COMMAND"]?
    workspace = File.tempname("noir-acp-spec", nil)
    Dir.mkdir(workspace, 0o700)
    ENV["NOIR_ACP_ALLOW_CUSTOM_COMMAND"] = "1"
    yield File.realpath(workspace)
  ensure
    ENV["NOIR_ACP_ALLOW_CUSTOM_COMMAND"] = previous
    FileUtils.rm_rf(workspace) if workspace
  end
{% end %}

describe LLM::ACPClient do
  {% if flag?(:windows) %}
    describe "#close" do
      it "removes an unused isolated directory and its empty npm marker" do
        cwd = File.tempname("noir-acp-cleanup")
        Dir.mkdir_p(File.join(cwd, "node_modules"))

        ACPClientWithAgentDirectory.new(cwd).close

        Dir.exists?(cwd).should be_false
      ensure
        FileUtils.rm_rf(cwd) if cwd
      end

      it "leaves files the agent created inside its npm marker" do
        cwd = File.tempname("noir-acp-cleanup")
        marker = File.join(cwd, "node_modules")
        Dir.mkdir_p(marker)
        file = File.join(marker, "agent-output.txt")
        File.write(file, "agent output")

        ACPClientWithAgentDirectory.new(cwd).close

        File.read(file).should eq("agent output")
      ensure
        FileUtils.rm_rf(cwd) if cwd
      end
    end
  {% end %}

  describe ".acp_provider?" do
    it "detects acp providers" do
      LLM::ACPClient.acp_provider?("acp:codex").should be_true
      LLM::ACPClient.acp_provider?("acp:gemini").should be_true
      LLM::ACPClient.acp_provider?("acp:claude").should be_true
      LLM::ACPClient.acp_provider?("openai").should be_false
    end
  end

  describe ".resolve_command" do
    # On Windows the npm shims run through `cmd.exe` (see `npm_shim`).
    shim = ->(command : String, args : Array(String)) do
      {% if flag?(:windows) %}
        {File.join(ENV["SystemRoot"], "System32", "cmd.exe"), ["/d", "/c", command] + args}
      {% else %}
        {command, args}
      {% end %}
    end

    it "maps codex to npx codex acp adapter" do
      LLM::ACPClient.resolve_command("acp:codex").should eq(shim.call("npx", ["@zed-industries/codex-acp"]))
    end

    it "maps gemini to experimental acp mode" do
      LLM::ACPClient.resolve_command("acp:gemini").should eq(shim.call("gemini", ["--experimental-acp"]))
    end

    it "maps claude to npx claude agent acp adapter" do
      LLM::ACPClient.resolve_command("acp:claude").should eq(shim.call("npx", ["@zed-industries/claude-agent-acp"]))
    end

    it "maps claude-code alias to npx claude agent acp adapter" do
      LLM::ACPClient.resolve_command("acp:claude-code").should eq(shim.call("npx", ["@zed-industries/claude-agent-acp"]))
    end

    {% if flag?(:windows) %}
      it "can actually launch an npm .cmd shim through cmd.exe" do
        command, _ = LLM::ACPClient.resolve_command("acp:codex")
        found = Process.run(command, ["/d", "/c", "where", "npx"]).success?
        pending! "npx is not installed" unless found
        Process.run(command, ["/d", "/c", "npx", "--version"], chdir: Dir.tempdir).success?.should be_true
      end
    {% end %}

    it "refuses an arbitrary command target (no code execution)" do
      ENV.delete("NOIR_ACP_ALLOW_CUSTOM_COMMAND")
      expect_raises(LLM::ACPClient::UnsupportedACPTargetError, /Unsupported ACP provider target/) do
        LLM::ACPClient.resolve_command("acp:rm -rf /")
      end
    end

    it "allows a custom command only with the explicit opt-in" do
      ENV["NOIR_ACP_ALLOW_CUSTOM_COMMAND"] = "1"
      begin
        command, args = LLM::ACPClient.resolve_command("acp:my-agent --flag")
        command.should eq("my-agent")
        args.should eq(["--flag"])
      ensure
        ENV.delete("NOIR_ACP_ALLOW_CUSTOM_COMMAND")
      end
    end
  end

  describe ".default_model" do
    it "uses target name when model is empty" do
      LLM::ACPClient.default_model("acp:codex", "").should eq("codex")
    end

    it "keeps explicit model when provided" do
      LLM::ACPClient.default_model("acp:codex", "custom-model").should eq("custom-model")
    end
  end

  # The agent asks before running a tool — a shell command, a file write. The
  # prompt driving it is source code from the tree being scanned, so a blanket
  # "yes" turns a scan of an untrusted repo into local code execution.
  describe "#answer_permission_request" do
    permission_request = JSON.parse(<<-JSON)
      {
        "sessionId": "s1",
        "toolCall": {"toolCallId": "t1", "title": "Run shell command", "kind": "execute"},
        "options": [
          {"optionId": "proceed_once", "name": "Yes", "kind": "allow_once"},
          {"optionId": "proceed_always", "name": "Yes, always", "kind": "allow_always"},
          {"optionId": "cancel", "name": "No", "kind": "reject_once"}
        ]
      }
      JSON

    it "rejects a tool permission request by default" do
      ENV.delete("NOIR_ACP_ALLOW_TOOL_PERMISSIONS")
      client = LLM::ACPClient.new("acp:gemini", "gemini")
      outcome = client.answer_permission_request(permission_request)["outcome"]
      outcome["outcome"].should eq("selected")
      outcome["optionId"].should eq("cancel")
    end

    it "allows only with the explicit opt-in, using an id the agent offered" do
      ENV["NOIR_ACP_ALLOW_TOOL_PERMISSIONS"] = "1"
      begin
        client = LLM::ACPClient.new("acp:gemini", "gemini")
        outcome = client.answer_permission_request(permission_request)["outcome"]
        outcome["outcome"].should eq("selected")
        # Not the hardcoded "allow-once" the old code invented — option ids
        # are agent-defined, and only `kind` is standardised.
        outcome["optionId"].should eq("proceed_once")
      ensure
        ENV.delete("NOIR_ACP_ALLOW_TOOL_PERMISSIONS")
      end
    end

    it "cancels when the agent offers no way to decline" do
      ENV.delete("NOIR_ACP_ALLOW_TOOL_PERMISSIONS")
      allow_only = JSON.parse(<<-JSON)
        {
          "sessionId": "s1",
          "toolCall": {"toolCallId": "t1", "title": "Write file", "kind": "edit"},
          "options": [{"optionId": "yes", "name": "Yes", "kind": "allow_once"}]
        }
        JSON

      client = LLM::ACPClient.new("acp:gemini", "gemini")
      outcome = client.answer_permission_request(allow_only)["outcome"]
      outcome["outcome"].should eq("cancelled")
      outcome["optionId"]?.should be_nil
    end
  end

  describe "#report_request_failure" do
    it "names the exception instead of swallowing it" do
      # A dead agent, a session that never spawned and a genuinely empty
      # answer all reach the caller as "". Without this report they are
      # indistinguishable, and the analyzer reads all three as "this code
      # defines no endpoints".
      events = [] of String
      sink = ->(msg : String) { events << msg; nil }
      client = LLM::ACPClient.new("acp:gemini", "gemini", sink)

      client.report_request_failure(IO::Error.new("Connection lost"))

      events.size.should eq(1)
      events[0].should contain("request failed")
      events[0].should contain("IO::Error")
      events[0].should contain("Connection lost")
    end

    it "is reached when the agent binary dies immediately" do
      # `false` exits before it can speak the protocol, standing in for a
      # crashed or missing agent. `request` still has to return "" — the
      # caller has no other contract — but it must not do so silently.
      ENV["NOIR_ACP_ALLOW_CUSTOM_COMMAND"] = "1"
      begin
        events = [] of String
        sink = ->(msg : String) { events << msg; nil }
        client = LLM::ACPClient.new("acp:false", "acp", sink)

        client.request("find endpoints").should eq("")
        events.any?(&.includes?("request failed")).should be_true
      ensure
        ENV.delete("NOIR_ACP_ALLOW_CUSTOM_COMMAND")
      end
    end
  end
end

describe LLM::ACPClient do
  describe "timeouts" do
    it "follows NOIR_AI_TIMEOUT for prompts and NOIR_AI_CONNECT_TIMEOUT for other requests" do
      ENV["NOIR_AI_TIMEOUT"] = "42"
      ENV["NOIR_AI_CONNECT_TIMEOUT"] = "7"
      begin
        LLM::ACPClient.prompt_timeout.should eq(42.seconds)
        LLM::ACPClient.request_timeout.should eq(7.seconds)
      ensure
        ENV.delete("NOIR_AI_TIMEOUT")
        ENV.delete("NOIR_AI_CONNECT_TIMEOUT")
      end
    end

    it "gives initialize room for a first-run npx download by default" do
      ENV.delete("NOIR_AI_CONNECT_TIMEOUT")
      (LLM::ACPClient.request_timeout > 30.seconds).should be_true
    end
  end

  describe "#report_stop_reason" do
    it "stays quiet on end_turn and reports anything else" do
      events = [] of String
      sink = ->(msg : String) { events << msg; nil }
      client = LLM::ACPClient.new("acp:gemini", "gemini", sink)

      client.report_stop_reason("end_turn")
      events.should be_empty

      client.report_stop_reason("refusal")
      events.should eq(["ACP: turn stopped with refusal"])
    end
  end

  describe "#request" do
    # A minimal ACP agent: answers each prompt with the id of the session it
    # was sent on, and ends every turn with `refusal`.
    fake_agent = <<-'SH'
      n=0
      while IFS= read -r line; do
        id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        case "$line" in
          *'"initialize"'*)
            printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1,"agentCapabilities":{}}}\n' "$id" ;;
          *'"session/new"'*)
            n=$((n+1))
            printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"s%s"}}\n' "$id" "$n" ;;
          *'"session/prompt"'*)
            printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s%s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"s%s"}}}}\n' "$n" "$n"
            printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"refusal"}}\n' "$id" ;;
        esac
      done
      SH

    {% unless flag?(:windows) %}
      # A fake `npx` first on PATH, so a built-in target (`acp:codex`) is
      # launched for real without npm. It records its working directory and
      # whether the npm marker is there, then runs `body`.
      with_fake_npx = ->(body : String, block : Proc(String, String, Nil)) do
        workspace = File.realpath(File.tempname("noir-acp-spec", nil).tap { |dir| Dir.mkdir(dir, 0o700) })
        saved = {"PATH" => ENV["PATH"]?, "NOIR_HOME" => ENV["NOIR_HOME"]?, "NOIR_ACP_CWD" => ENV["NOIR_ACP_CWD"]?}
        begin
          bin = File.join(workspace, "bin")
          Dir.mkdir(bin)
          record = File.join(workspace, "record")
          File.write(File.join(bin, "npx"), %(#!/bin/sh\necho "cwd=$(pwd -P)" >> "#{record}"\n[ -d node_modules ] && echo marker >> "#{record}"\n) + body, perm: 0o700)
          ENV["PATH"] = "#{bin}:#{saved["PATH"]}"
          ENV["NOIR_HOME"] = File.join(workspace, "home")
          ENV.delete("NOIR_ACP_CWD")
          block.call(workspace, record)
        ensure
          saved.each { |key, value| value ? (ENV[key] = value) : ENV.delete(key) }
          FileUtils.rm_rf(workspace)
        end
        nil
      end

      it "launches a built-in npx target from a private directory under NOIR_HOME, with an npm marker" do
        with_fake_npx.call("exit 0\n", ->(workspace : String, record : String) do
          scan_dir = File.join(workspace, "scan")
          Dir.mkdir_p(File.join(scan_dir, "node_modules", ".bin"))
          Dir.cd(scan_dir) do
            client = LLM::ACPClient.new("acp:codex", "codex")
            client.request("find endpoints").should eq("")
            lines = File.read_lines(record)
            agent_dir = lines.first.lchop("cwd=")
            File.dirname(agent_dir).should eq(File.realpath(File.join(workspace, "home", "acp")))
            agent_dir.starts_with?(scan_dir).should be_false
            lines.should contain("marker")
            (File.info(File.join(workspace, "home", "acp")).permissions.value & 0o777).should eq(0o700)
            File.exists?(agent_dir).should be_false
          ensure
            client.try(&.close)
          end
          nil
        end)
      end

      it "gives session/new the private directory by default and NOIR_ACP_CWD when set" do
        sessions = %(cwd_seen=$(printf '%s' "$line" | sed -n 's/.*"cwd":"\\([^"]*\\)".*/\\1/p'); [ -n "$cwd_seen" ] && echo "session=$cwd_seen" >> "$RECORD"\n)
        agent = fake_agent.sub("while IFS= read -r line; do\n", "while IFS= read -r line; do\n" + sessions)
        with_fake_npx.call(%(RECORD="$(dirname "$0")/../record"\n) + agent, ->(workspace : String, record : String) do
          Dir.cd(workspace) do
            client = LLM::ACPClient.new("acp:codex", "codex")
            client.request("bundle", "").should eq("s1")
            agent_dir = File.read_lines(record).first.lchop("cwd=")
            File.read_lines(record).should contain("session=#{agent_dir}")

            ENV["NOIR_ACP_CWD"] = "scan"
            client.request("bundle", "").should eq("s2")
            File.read_lines(record).should contain("session=#{File.join(workspace, "scan")}")
          ensure
            client.try(&.close)
          end
          nil
        end)
      end

      it "removes the process directory on rotation and repeated close" do
        with_fake_npx.call(%(: > acp-work-file\n) + fake_agent, ->(workspace : String, record : String) do
          Dir.cd(workspace) do
            client = LLM::ACPClient.new("acp:codex", "codex")
            max = LLM::ACPClient::MAX_SESSIONS_PER_AGENT
            max.times { |i| client.request("bundle", "").should eq("s#{i + 1}") }
            dirs = -> { File.read_lines(record).select(&.starts_with?("cwd=")).map(&.lchop("cwd=")) }
            first_dir = dirs.call.first
            (File.info(first_dir).permissions.value & 0o777).should eq(0o700)
            File.exists?(File.join(first_dir, "acp-work-file")).should be_true

            client.request("bundle", "").should eq("s1")
            File.exists?(first_dir).should be_false
            second_dir = dirs.call.last
            second_dir.should_not eq(first_dir)
            Dir.exists?(second_dir).should be_true

            client.close
            client.close
            File.exists?(second_dir).should be_false
          ensure
            client.try(&.close)
          end
          nil
        end)
      end

      it "runs a custom command from Noir's working directory with its arguments unchanged" do
        with_acp_process_workspace do |workspace|
          record = File.join(workspace, "cwd")
          File.write(File.join(workspace, "agent.sh"), %(pwd -P > "$1"\n))
          saved_home = ENV["NOIR_HOME"]?
          ENV["NOIR_HOME"] = File.join(workspace, "home")
          Dir.cd(workspace) do
            client = LLM::ACPClient.new("acp:sh agent.sh cwd", "acp")
            client.command.should eq("sh")
            client.args.should eq(["agent.sh", "cwd"])
            client.request("find endpoints").should eq("")
            File.read(record).strip.should eq(workspace)
            Dir.exists?(File.join(workspace, "home", "acp")).should be_false
          ensure
            client.try(&.close)
          end
        ensure
          saved_home ? (ENV["NOIR_HOME"] = saved_home) : ENV.delete("NOIR_HOME")
        end
      end
    {% end %}

    it "opens a fresh session per request, restarts the agent past the cap and reports a non-end_turn stop" do
      {% if flag?(:windows) %}
        pending! "fake agent is a POSIX shell script"
      {% end %}
      script = File.tempname("fake_acp_agent", ".sh")
      File.write(script, fake_agent)
      ENV["NOIR_ACP_ALLOW_CUSTOM_COMMAND"] = "1"
      events = [] of String
      sink = ->(msg : String) { events << msg; nil }
      client = LLM::ACPClient.new("acp:sh #{script}", "acp", sink)
      begin
        client.request("bundle one", "").should eq("s1")
        client.request("bundle two", "").should eq("s2")
        events.count(&.includes?("turn stopped with refusal")).should eq(2)

        max = LLM::ACPClient::MAX_SESSIONS_PER_AGENT
        (3..max).each { |i| client.request("bundle", "").should eq("s#{i}") }
        # Past the cap the agent is restarted, so its session ids start over.
        client.request("bundle", "").should eq("s1")
      ensure
        client.close
        ENV.delete("NOIR_ACP_ALLOW_CUSTOM_COMMAND")
        File.delete?(script)
      end
    end
  end
end

describe LLM::AdapterFactory do
  it "returns ACP adapter for acp providers" do
    adapter = LLM::AdapterFactory.for("acp:codex", "", nil)
    adapter.should be_a(LLM::ACPClient)
    adapter.close
  end

  it "enables native tool-calling for openai provider" do
    adapter = LLM::AdapterFactory.for("openai", "gpt-4o-mini", nil)
    adapter.should be_a(LLM::GeneralAdapter)
    adapter.supports_native_tool_calling?.should be_true
  end

  it "enables native tool-calling for github provider url" do
    adapter = LLM::AdapterFactory.for("https://models.github.ai/inference/chat/completions", "gpt-4o", nil)
    adapter.should be_a(LLM::GeneralAdapter)
    adapter.supports_native_tool_calling?.should be_true
  end

  it "disables native tool-calling for non-allowlisted providers" do
    adapter = LLM::AdapterFactory.for("azure", "gpt-4o", nil)
    adapter.should be_a(LLM::GeneralAdapter)
    adapter.supports_native_tool_calling?.should be_false
  end

  it "keeps default allowlist when custom allowlist is nil" do
    LLM::AdapterFactory.native_tool_calling_enabled_for_provider?("openai", nil).should be_true
    LLM::AdapterFactory.native_tool_calling_enabled_for_provider?("azure", nil).should be_false
  end

  it "applies custom allowlist when provided" do
    adapter = LLM::AdapterFactory.for("openai", "gpt-4o-mini", nil, nil, ["github"])
    adapter.should be_a(LLM::GeneralAdapter)
    adapter.supports_native_tool_calling?.should be_false

    adapter2 = LLM::AdapterFactory.for("github", "gpt-4o", nil, nil, ["github"])
    adapter2.should be_a(LLM::GeneralAdapter)
    adapter2.supports_native_tool_calling?.should be_true
  end

  it "canonicalizes URL entries in custom allowlist" do
    LLM::AdapterFactory.native_tool_calling_enabled_for_provider?("openai", ["https://api.openai.com/v1"]).should be_true
    LLM::AdapterFactory.native_tool_calling_enabled_for_provider?("xai", ["https://api.x.ai/v1"]).should be_true
    LLM::AdapterFactory.native_tool_calling_enabled_for_provider?("github", ["https://models.github.ai/inference/chat/completions"]).should be_true
  end
end
