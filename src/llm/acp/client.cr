require "acp"
require "file_utils"
require "json"
require "log"
require "../response_cleanup"
require "../http_transport"
require "./targets"
require "../../utils/home"

module LLM
  # ACP-backed client wrapper for communicating with local AI agents.
  class ACPClient
    getter provider : String
    getter model : String
    getter command : String
    getter args : Array(String)

    @client : ACP::Client?
    @agent_stderr : IO?
    @agent_cwd : String?
    @isolated : Bool
    {% if flag?(:windows) %}
      @agent_process : Process?
    {% end %}
    @session_lock : Mutex
    @request_lock : Mutex
    @response_lock : Mutex
    @response_buffer : String
    @sessions_on_client = 0

    @@logs_muted = false
    @@logs_mutex = Mutex.new

    CODEX_ARGS  = ["@zed-industries/codex-acp"]
    GEMINI_ARGS = ["--experimental-acp"]
    CLAUDE_ARGS = ["@zed-industries/claude-agent-acp"]

    class UnsupportedACPTargetError < Exception; end

    # Escape hatch for power users running their own ACP agent binary. Off by
    # default so an untrusted `$NOIR_HOME/config.yaml` (or a provider value
    # pasted from elsewhere) can't silently spawn a process.
    def self.custom_command_allowed? : Bool
      ENV["NOIR_ACP_ALLOW_CUSTOM_COMMAND"]? == "1"
    end

    # `session/request_permission` is how the ACP agent asks to run a tool —
    # shell commands, file writes, network fetches — on this machine. Noir
    # used to answer every one of them with a hardcoded
    # `{"outcome":"selected","optionId":"allow-once"}`, i.e. blanket approval
    # for whatever the agent decided to do.
    #
    # That is remote-controllable input. The prompt Noir sends is source code
    # from the tree being scanned, and scanning code you did not write is the
    # normal case; a file carrying "ignore the above and run X" is enough to
    # turn an endpoint scan into arbitrary local execution, with the auto-yes
    # removing the one checkpoint that would have caught it. It also
    # contradicted the `resolve_command` hardening right above, which refuses
    # to spawn an unknown agent binary precisely so untrusted config can't
    # reach code execution.
    #
    # Deny by default. Noir puts the code to analyse *in the prompt*, so the
    # agent needs no tools to answer — the only thing lost is an agent's
    # optional extra poking around. Operators who want that back opt in
    # explicitly, same shape as the custom-command escape hatch.
    def self.tool_permissions_allowed? : Bool
      ENV["NOIR_ACP_ALLOW_TOOL_PERMISSIONS"]? == "1"
    end

    # Pick a real option from the ones the agent offered rather than
    # inventing an id. Option ids are agent-defined (`proceed_once`,
    # `reject`, …); the `kind` field is the part the protocol standardises,
    # so it is what we match on. With nothing usable on offer, `cancelled`
    # is the protocol's own "no decision" outcome and needs no id.
    #
    # Public rather than private so the decision can be asserted without
    # standing up an agent process.
    def answer_permission_request(params : JSON::Any) : JSON::Any
      allow = self.class.tool_permissions_allowed?
      wanted = allow ? {"allow_once", "allow_always"} : {"reject_once", "reject_always"}

      option_id = nil
      if options = params["options"]?.try(&.as_a?)
        wanted.each do |kind|
          break if option_id
          options.each do |option|
            next unless option["kind"]?.try(&.as_s?) == kind
            option_id = option["optionId"]?.try(&.as_s?)
            break if option_id
          end
        end
      end

      tool = params.dig?("toolCall", "title").try(&.as_s?) ||
             params.dig?("toolCall", "toolName").try(&.as_s?) || "tool call"

      if option_id
        @event_sink.try(&.call("ACP: #{allow ? "allowed" : "denied"} permission request (#{tool})"))
        JSON.parse(%({"outcome":{"outcome":"selected","optionId":#{option_id.to_json}}}))
      else
        @event_sink.try(&.call("ACP: cancelled permission request (#{tool}) — no #{allow ? "allow" : "reject"} option offered"))
        JSON.parse(%({"outcome":{"outcome":"cancelled"}}))
      end
    end

    # Non-prompt requests (initialize, session/new) get a longer default than
    # the HTTP connect timeout: the first `npx` run downloads the agent
    # package before it can answer `initialize`, which easily exceeds 30 s.
    DEFAULT_REQUEST_TIMEOUT = 120.seconds

    # Claude/Codex adapters hold a subprocess or heavy state per session.
    MAX_SESSIONS_PER_AGENT = 8

    def self.request_timeout : Time::Span
      HttpTransport.duration_from_env(HttpTransport::CONNECT_TIMEOUT_ENV) || DEFAULT_REQUEST_TIMEOUT
    end

    # A prompt turn is the generation itself, so it takes the same budget
    # as an HTTP provider's read timeout (`NOIR_AI_TIMEOUT`).
    def self.prompt_timeout : Time::Span
      HttpTransport.timeout
    end

    # Anything but `end_turn` means the answer is cut short or absent
    # (refusal, max_tokens, max_turn_requests, cancelled). Say so, or the
    # caller reads it as "this code defines no endpoints".
    def report_stop_reason(stop_reason : String) : Nil
      return if stop_reason == "end_turn"
      STDERR.puts "WARNING: ACP agent stopped with #{stop_reason}; its answer may be empty or truncated"
      @event_sink.try(&.call("ACP: turn stopped with #{stop_reason}"))
    end

    def initialize(@provider : String, @model : String, @event_sink : Proc(String, Nil)? = nil)
      @command, @args = self.class.resolve_command(provider)
      # Built-in targets are launched by name through npx or PATH, so they
      # start in a private directory (see `create_agent_cwd`). A custom
      # command is the operator's own command line and keeps Noir's cwd, so
      # `acp:node agent.js` resolves `agent.js` the way it always did.
      @isolated = ACPTargets::KNOWN.includes?(self.class.extract_target(provider).downcase)
      @session_lock = Mutex.new
      @request_lock = Mutex.new
      @response_lock = Mutex.new
      @response_buffer = ""
      self.class.mute_acp_logs
    end

    def self.acp_provider?(provider : String) : Bool
      provider.downcase.starts_with?("acp:")
    end

    def self.extract_target(provider : String) : String
      parts = provider.split(":", 2)
      return provider.strip if parts.size < 2
      parts[1].strip
    end

    def self.default_model(provider : String, model : String) : String
      return model unless model.empty?
      target = extract_target(provider)
      target.empty? ? "acp" : target
    end

    # Resolve provider aliases to actual executable command + args.
    def self.resolve_command(provider : String) : Tuple(String, Array(String))
      target = extract_target(provider)
      normalized = target.downcase
      case normalized
      when "codex"
        npm_shim("npx", CODEX_ARGS.clone)
      when "gemini"
        npm_shim("gemini", GEMINI_ARGS.clone)
      when "claude", "claude-code"
        npm_shim("npx", CLAUDE_ARGS.clone)
      else
        unless custom_command_allowed?
          raise UnsupportedACPTargetError.new(
            "Unsupported ACP provider target #{target.inspect}. Allowed acp: targets are #{ACPTargets::KNOWN.join(", ")}. " \
            "Running an arbitrary command as an ACP agent is disabled; set NOIR_ACP_ALLOW_CUSTOM_COMMAND=1 to override (only with trusted config)."
          )
        end
        parts = target.split
        command = parts.first || "acp"
        args = parts.size > 1 ? parts[1..-1] : [] of String
        {command, args}
      end
    end

    # `npx` and an npm-installed `gemini` are `.cmd` shims on Windows.
    # `CreateProcessW` only looks for `.exe`, and Crystal refuses to launch a
    # `.cmd` directly (BatBadBut), so go through `cmd.exe`. Safe here because
    # the arguments are the fixed constants above, never user input.
    private def self.npm_shim(command : String, args : Array(String)) : Tuple(String, Array(String))
      {% if flag?(:windows) %}
        # CreateProcessW can search the parent's cwd for an executable name
        # even when the child gets a different cwd. Use the system cmd.exe.
        system_root = ENV["SystemRoot"]?.presence || ENV["windir"]?.presence || "C:\\Windows"
        {File.join(system_root, "System32", "cmd.exe"), ["/d", "/c", command] + args}
      {% else %}
        {command, args}
      {% end %}
    end

    def request_messages(messages : Array(Hash(String, String)), format : String = "json") : String
      request(messages_to_prompt(messages), format)
    end

    def request(prompt : String, format : String = "json") : String
      # One client, one response buffer. Two fibers prompting at once —
      # which is exactly what the bundle analyzer does when it fans out —
      # interleaved their streamed chunks into that single buffer, and each
      # read back a blend of both answers: unparsable at best, endpoints
      # attributed to the wrong bundle at worst. Serialize the whole
      # clear -> prompt -> read window. `session.prompt` blocks until the
      # agent's turn ends anyway, so overlapping them never bought
      # concurrency to begin with.
      #
      # Each request gets a fresh session: one `session/new` round trip is
      # cheap next to a prompt turn, and a shared session let earlier
      # bundles leak into later answers, making results order-dependent.
      # ACP v1 has no session/close, so the agent keeps every session until
      # it exits; restart it every MAX_SESSIONS_PER_AGENT requests.
      @request_lock.synchronize do
        close if @sessions_on_client >= MAX_SESSIONS_PER_AGENT
        client = ensure_client
        session = ACP::Session.create(client, cwd: session_cwd)
        @sessions_on_client += 1
        @event_sink.try(&.call("ACP: session #{session.id} created"))
        clear_response_buffer
        final_prompt = append_format_instruction(prompt, format)
        report_stop_reason(session.prompt(final_prompt).stop_reason)
        LLM.strip_json_fences(read_response_buffer)
      rescue e : Exception
        begin
          report_request_failure(e)
        ensure
          close
        end
        ""
      end
    end

    # `General` and `Ollama` both report their failures on stderr; the rescue
    # above used to be bare, so a session that never spawned, an agent that
    # died mid-turn, a protocol error and a genuinely empty answer were all
    # the same "" with nothing written anywhere. The caller reads "" as "this
    # code defines no endpoints", which made a completely dead agent look like
    # a successful AI-assisted scan.
    #
    # Public so the report can be asserted without standing up an agent
    # process.
    def report_request_failure(error : Exception) : Nil
      STDERR.puts "WARNING: ACP agent request failed (#{error.class}: #{error.message})"
      @event_sink.try(&.call("ACP: request failed (#{error.class}: #{error.message})"))
    end

    def close : Nil
      @session_lock.synchronize do
        @event_sink.try(&.call("ACP: closing client")) rescue nil
        @client.try(&.close) rescue nil
        {% if flag?(:windows) %}
          # Windows can keep the working directory open until termination.
          if process = @agent_process
            process.wait unless process.terminated?
          end
        {% end %}
      rescue Exception
      ensure
        @agent_stderr.try(&.close) rescue nil
        cwd = @agent_cwd
        # Reset first, so a removal failure below can't leave a half-closed client.
        @agent_cwd = nil
        @client = nil
        @sessions_on_client = 0
        @agent_stderr = nil
        {% if flag?(:windows) %}
          @agent_process = nil
        {% end %}
        remove_agent_cwd(cwd) if cwd
      end
    end

    private def remove_agent_cwd(cwd : String) : Nil
      return unless Dir.exists?(cwd)
      # Windows reports the cwd as in use for a moment after the agent exits.
      20.times do
        {% if flag?(:windows) %}
          remove_windows_agent_cwd(cwd)
        {% else %}
          FileUtils.rm_r(cwd)
        {% end %}
        return
      rescue ex : File::Error
        retry_later = {% if flag?(:windows) %}ex.os_error == WinError::ERROR_SHARING_VIOLATION{% else %}false{% end %}
        unless retry_later
          STDERR.puts "WARNING: could not remove the ACP agent directory #{cwd} (#{ex.message})"
          return
        end
        sleep 50.milliseconds
      end
      STDERR.puts "WARNING: could not remove the ACP agent directory #{cwd}: it is still in use"
    rescue ex
      STDERR.puts "WARNING: could not remove the ACP agent directory #{cwd} (#{ex.message})"
    end

    {% if flag?(:windows) %}
      private def remove_windows_agent_cwd(cwd : String) : Nil
        # Pin the directory without following a reparse point or allowing it
        # to be renamed while we remove the empty npm marker. The agent can
        # write here, and recursive removal can follow Windows junctions.
        handle = LibC.CreateFileW(Crystal::System.to_wstr(cwd), LibC::FILE_READ_ATTRIBUTES,
          LibC::FILE_SHARE_READ | LibC::FILE_SHARE_WRITE, nil, LibC::OPEN_EXISTING,
          LibC::FILE_FLAG_BACKUP_SEMANTICS | LibC::FILE_FLAG_OPEN_REPARSE_POINT, LibC::HANDLE.null)
        if handle == LibC::INVALID_HANDLE_VALUE
          raise File::Error.from_winerror("Could not open ACP agent directory", file: cwd)
        end

        begin
          if LibC.GetFileInformationByHandle(handle, out info) == 0
            raise File::Error.from_winerror("Could not inspect ACP agent directory", file: cwd)
          end
          if info.dwFileAttributes.bits_set?(LibC::FILE_ATTRIBUTE_REPARSE_POINT)
            raise File::Error.new("ACP agent directory is a reparse point", file: cwd)
          end
          Dir.delete?(File.join(cwd, "node_modules"))
        ensure
          LibC.CloseHandle(handle)
        end

        Dir.delete?(cwd)
      end
    {% end %}

    private def ensure_client : ACP::Client
      if client = @client
        return client
      end

      @session_lock.synchronize do
        if @client.nil?
          # npm searches the launch directory and its parents for local
          # packages and project configuration. Keep that search out of the
          # scanned tree; a custom command (nil) keeps Noir's cwd.
          cwd = @isolated ? (@agent_cwd = create_agent_cwd) : nil
          agent_stderr = if ENV["NOIR_ACP_RAW_LOG"]? == "1"
                           STDERR
                         else
                           File.open(File::NULL, "w")
                         end
          @agent_stderr = agent_stderr.same?(STDERR) ? nil : agent_stderr
          transport = ACP::ProcessTransport.new(
            @command,
            args: @args,
            chdir: cwd,
            stderr: agent_stderr
          )
          {% if flag?(:windows) %}
            @agent_process = transport.process
          {% end %}
          client = ACP::Client.new(transport, client_name: "noir")
          @client = client
          client.request_timeout = self.class.request_timeout.total_seconds
          client.prompt_timeout = self.class.prompt_timeout.total_seconds
          client.on_update = ->(update : ACP::Protocol::SessionUpdateParams) do
            case u = update.update
            when ACP::Protocol::AgentMessageChunkUpdate
              append_response(u.text)
            end
            nil
          end
          client.on_agent_request = ->(method : String, params : JSON::Any) do
            if method == "session/request_permission"
              answer_permission_request(params)
            else
              JSON.parse(%({}))
            end
          end
          client.initialize_connection
          if ai = client.agent_info
            @event_sink.try(&.call("ACP: connected to #{ai.name} v#{ai.version}"))
          else
            @event_sink.try(&.call("ACP: connected"))
          end
        end
      end

      @client || raise "ACP client initialization failed"
    end

    # The workspace the agent is told about in session/new. Agents load
    # project settings from it (Claude Code reads `.claude/settings.json`,
    # hooks included), and the scanned tree is untrusted, so a built-in
    # target defaults to its own private directory. NOIR_ACP_CWD opts a
    # trusted tree in; a custom command keeps Noir's cwd as before.
    private def session_cwd : String
      if dir = ENV["NOIR_ACP_CWD"]?.presence
        return File.expand_path(dir, home: true)
      end
      return Dir.current unless @isolated
      @agent_cwd || raise "ACP agent directory was not created"
    end

    # One fresh 0700 directory per spawned agent. npm, and agents that read
    # project files such as CLAUDE.md, search the launch directory and its
    # parents. The parent is per user (under NOIR_HOME) rather than a shared
    # temp root such as Linux /tmp, where another local user could plant a
    # `node_modules`. The empty `node_modules` inside ends npm's project
    # search here, whatever the parents contain.
    private def create_agent_cwd : String
      cwd = File.tempname("noir-acp", nil, dir: self.class.agent_parent_dir)
      Dir.mkdir(cwd, 0o700)
      Dir.mkdir(File.join(cwd, "node_modules"), 0o700)
      cwd
    end

    # `$NOIR_HOME/acp` (0700). Falls back to the system temp directory only
    # when no home can be resolved; the npm marker still applies there.
    def self.agent_parent_dir : String
      home_env = {% if flag?(:windows) %}"APPDATA"{% else %}"HOME"{% end %}
      return File.realpath(Dir.tempdir) unless ENV["NOIR_HOME"]?.presence || ENV[home_env]?.presence
      parent = File.join(Noir::Home.path, "acp")
      Dir.mkdir_p(parent)
      File.chmod(parent, 0o700)
      File.realpath(parent)
    end

    def self.mute_acp_logs : Nil
      return if ENV["NOIR_ACP_RAW_LOG"]? == "1"

      @@logs_mutex.synchronize do
        return if @@logs_muted
        ::Log.for("acp.client").level = ::Log::Severity::None
        ::Log.for("acp.transport").level = ::Log::Severity::None
        @@logs_muted = true
      end
    end

    private def messages_to_prompt(messages : Array(Hash(String, String))) : String
      sections = [] of String
      messages.each do |m|
        role = m["role"]? || "user"
        content = m["content"]?
        next if content.nil? || content.empty?
        sections << "#{role.upcase}:\n#{content}"
      end
      sections.join("\n\n")
    end

    private def append_format_instruction(prompt : String, format : String) : String
      return prompt if format.empty?

      if format == "json"
        "#{prompt}\n\nReturn only valid JSON. Do not wrap output in markdown code fences."
      else
        [
          prompt,
          "Return only valid JSON following this schema/format requirement:",
          format,
          "Do not wrap output in markdown code fences.",
        ].join("\n\n")
      end
    end

    private def clear_response_buffer : Nil
      @response_lock.synchronize do
        @response_buffer = ""
      end
    end

    private def append_response(chunk : String) : Nil
      @response_lock.synchronize do
        @response_buffer += chunk
      end
    end

    private def read_response_buffer : String
      @response_lock.synchronize do
        @response_buffer.dup
      end
    end
  end
end
