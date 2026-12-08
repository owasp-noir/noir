require "../../../../spec_helper"
require "../../../../../src/analyzer/analyzers/llm_analyzers/unified_ai"
require "file_utils"

class Analyzer::AI::Unified
  def __test_agentic_enabled : Bool
    @use_agentic
  end

  def __test_run_agent_tool(action : String, args_json : String) : String
    run_agent_tool(action, JSON.parse(args_json))
  end

  def __test_parse_agent_action(payload : String)
    parse_agent_action(payload)
  end

  def __test_append_agent_message(messages : Array(Hash(String, String)), role : String, content : String)
    append_agent_message(messages, role, content)
  end

  def __test_agent_context_limits : {Int32, Int32}
    {AGENT_CONTEXT_MAX_DYNAMIC_MESSAGES, AGENT_CONTEXT_MAX_CHARS}
  end

  def __test_estimate_messages_chars(messages : Array(Hash(String, String))) : Int32
    estimate_messages_chars(messages)
  end

  def __test_agent_tool_cache_size : Int32
    @agent_tool_cache.size
  end

  def __test_agent_tool_result_char_limit : Int32
    AGENT_TOOL_RESULT_MAX_CHARS
  end

  def __test_compact_tool_result(result : String) : String
    compact_tool_result(result)
  end

  def __test_agent_endpoints(adapter : LLM::Adapter) : Array(String)
    raise "Agent did not finalize" unless analyze_with_agentic_workflow(adapter)
    @result.map(&.url)
  end
end

private class AgentReplySequence
  include LLM::Adapter

  def initialize(@replies : Array(String))
  end

  def request_messages(messages : Messages, format : String = "json") : String
    @replies.shift
  end

  def request(prompt : String, format : String = "json") : String
    @replies.shift
  end
end

private def build_ai_options(base_dir : String, ai_agent : Bool = true) : Hash(String, YAML::Any)
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(base_dir)])
  options["ai_provider"] = YAML::Any.new("openai")
  options["ai_model"] = YAML::Any.new("gpt-4o-mini")
  options["ai_agent"] = YAML::Any.new(ai_agent)
  options["ai_max_token"] = YAML::Any.new(1024)
  options
end

describe Analyzer::AI::Unified do
  describe "agentic helpers" do
    it "asks once to read the code when nothing finalized appears in the tool results" do
      temp_dir = File.tempname
      Dir.mkdir(temp_dir)
      begin
        File.write(File.join(temp_dir, "app.js"), "app.get('/users', h)")
        finalize = {action: "finalize", args: {endpoints: [{url: "/users"}]}}.to_json
        adapter = AgentReplySequence.new([finalize, %({"action":"read_file","args":{"path":"app.js"}}), finalize])
        analyzer = Analyzer::AI::Unified.new(build_ai_options(temp_dir))
        analyzer.__test_agent_endpoints(adapter).should eq(["/users"])
      ensure
        FileUtils.rm_rf(temp_dir)
      end
    end

    it "accepts an empty result after that one retry instead of looping" do
      temp_dir = File.tempname
      Dir.mkdir(temp_dir)
      begin
        finalize = {action: "finalize", args: {endpoints: [{url: "/ghost"}]}}.to_json
        adapter = AgentReplySequence.new([finalize, finalize])
        analyzer = Analyzer::AI::Unified.new(build_ai_options(temp_dir))
        analyzer.__test_agent_endpoints(adapter).should be_empty
      ensure
        FileUtils.rm_rf(temp_dir)
      end
    end

    it "grounds finalize against the text returned by tools" do
      temp_dir = File.tempname
      Dir.mkdir(temp_dir)
      begin
        File.write(File.join(temp_dir, "read.js"), "app.get('/User-Profile', h)")
        File.write(File.join(temp_dir, "search.js"), "app.get('/order_history', h)")
        adapter = AgentReplySequence.new([
          %({"action":"read_file","args":{"path":"read.js"}}),
          %({"action":"grep","args":{"pattern":"order_history","file_pattern":"*.js"}}),
          {action: "finalize", args: {endpoints: ["/user-profile", "/order-history", "/missing-route"].map { |url| {url: url} }}}.to_json,
        ])
        analyzer = Analyzer::AI::Unified.new(build_ai_options(temp_dir))
        analyzer.__test_agent_endpoints(adapter).should eq(["/user-profile", "/order-history"])
      ensure
        FileUtils.rm_rf(temp_dir)
      end
    end

    it "enables agentic mode from option" do
      options = build_ai_options(".", true)
      analyzer = Analyzer::AI::Unified.new(options)
      analyzer.__test_agentic_enabled.should be_true
    end

    it "blocks read_file for paths outside base path" do
      temp_dir = File.tempname
      outside_file = File.tempname
      Dir.mkdir(temp_dir)
      begin
        File.write(outside_file, "outside")
        analyzer = Analyzer::AI::Unified.new(build_ai_options(temp_dir))
        result = analyzer.__test_run_agent_tool("read_file", %({"path":"#{outside_file}"}))
        result.should contain("outside base paths")
      ensure
        FileUtils.rm_rf(temp_dir)
        File.delete(outside_file) if File.exists?(outside_file)
      end
    end

    # The agent tools walk the filesystem themselves, which is why
    # `unified_ai.cr` sits on the directory-walk allowlist in
    # `spec/unit_test/analyzer/layering_boundary_spec.cr`. That exemption is
    # from the walk, never from what the walk enforces: an excluded file
    # reached the provider through read_file, showed up in list_directory
    # and was greppable, so `--exclude-path secrets/` kept a tree out of the
    # report and shipped it to the LLM anyway.
    it "applies --exclude-path to every agent tool that walks the tree" do
      temp_dir = File.tempname
      Dir.mkdir(temp_dir)
      begin
        Dir.mkdir(File.join(temp_dir, "secrets"))
        File.write(File.join(temp_dir, "secrets", "keys.py"), "AWS_SECRET = 'redacted'")
        File.write(File.join(temp_dir, "app.py"), "AWS_SECRET = 'in-scope'")

        options = build_ai_options(temp_dir)
        options["exclude_path"] = YAML::Any.new("secrets/")
        analyzer = Analyzer::AI::Unified.new(options)

        read = analyzer.__test_run_agent_tool("read_file", %({"path":"secrets/keys.py"}))
        read.should contain("--exclude-path")
        read.should_not contain("redacted")

        listing = analyzer.__test_run_agent_tool("list_directory", %({"path":"."}))
        listing.should_not contain("secrets")
        listing.should contain("app.py")

        grep = analyzer.__test_run_agent_tool("grep",
          %({"pattern":"AWS_SECRET","path":".","file_pattern":"*.py"}))
        grep.should_not contain("secrets/keys.py")
        grep.should contain("app.py")
      ensure
        FileUtils.rm_rf(temp_dir)
      end
    end

    # A directory symlink is not a second copy of the tree: glob never
    # followed one, and a link back to the parent must not make grep walk
    # until the match cap. The nested file is the `root/**/pattern` case.
    it "greps nested files and does not follow a directory symlink" do
      temp_dir = File.tempname("noir-agent-grep-symlink")
      outside = File.tempname("noir-agent-grep-symlink-outside")
      Dir.mkdir_p(temp_dir)
      Dir.mkdir_p(outside)
      begin
        File.write(File.join(temp_dir, "routes.cr"), "get \"/health\" do\nend\n")
        Dir.mkdir_p(File.join(temp_dir, "api"))
        File.write(File.join(temp_dir, "api", "users.cr"), "get \"/users\" do\nend\n")
        File.write(File.join(outside, "secret.cr"), "get \"/secret-leak\" do\nend\n")
        File.symlink(temp_dir, File.join(temp_dir, "cycle"))
        File.symlink(outside, File.join(temp_dir, "vendor"))

        analyzer = Analyzer::AI::Unified.new(build_ai_options(temp_dir))
        started = Time.instant
        result = analyzer.__test_run_agent_tool("grep", %({"pattern":"get","path":".","file_pattern":"*.cr"}))
        (Time.instant - started).should be < 5.seconds
        result.should contain("routes.cr:1:")
        result.should contain("api/users.cr:1:")
        result.should_not contain("cycle/")
        result.should_not contain("vendor/")
        result.should_not contain("secret-leak")

        # A file root used to be a literal glob, so `file_pattern` did not apply.
        one = analyzer.__test_run_agent_tool("grep", %({"pattern":"health","path":"routes.cr","file_pattern":"*.py"}))
        one.should contain("routes.cr:1:")
        one.should_not contain("users.cr")
      ensure
        FileUtils.rm_rf(temp_dir)
        FileUtils.rm_rf(outside)
      end
    end

    # `File.symlink?` is false for an NTFS junction, and a directory listing
    # follows it. List and grep both have to reject the resolved path, and
    # grep has to stop when the same real directory comes back through
    # another spelling. A directory symlink on other platforms is skipped
    # before that check.
    {% if flag?(:windows) %}
      it "does not list or grep a directory junction outside the scan base" do
        root = File.tempname("noir-agent-list-junction")
        outside = File.tempname("noir-agent-list-outside")
        begin
          Dir.mkdir_p(root)
          Dir.mkdir_p(outside)
          File.write(File.join(root, "app.py"), "TOKEN = 'inside'\n")
          File.write(File.join(outside, "secret.py"), "TOKEN = 'OUTSIDE_LEAK'\n")
          link = File.join(root, "vendor")
          Process.run("cmd.exe", ["/d", "/c", "mklink", "/J", link.gsub('/', '\\'), outside.gsub('/', '\\')]).success?.should be_true

          analyzer = Analyzer::AI::Unified.new(build_ai_options(root))
          listing = analyzer.__test_run_agent_tool("list_directory", %({"path":"."}))
          listing.should contain("app.py")
          listing.should_not contain("vendor")
          listing.should_not contain("secret.py")
          listing.should_not contain("OUTSIDE_LEAK")

          grep = analyzer.__test_run_agent_tool("grep", %({"pattern":"TOKEN","path":".","file_pattern":"*.py"}))
          grep.should contain("app.py")
          grep.should_not contain("secret.py")
          grep.should_not contain("OUTSIDE_LEAK")
        ensure
          Process.run("cmd.exe", ["/d", "/c", "rmdir", File.join(root, "vendor").gsub('/', '\\')])
          FileUtils.rm_rf(root)
          FileUtils.rm_rf(outside)
        end
      end

      # No matching file is yielded, so a glob that recurses into the junction
      # never hits the match cap. The walk has to notice the real directory
      # was already listed.
      it "returns from grep when a junction points back at the scan base" do
        project = File.tempname("noir-agent-grep-junction-cycle")
        Dir.mkdir_p(project)
        linked = File.join(project, "cycle")
        begin
          File.write(File.join(project, "readme.txt"), "hello\n")
          Process.run("cmd.exe", ["/d", "/c", "mklink", "/J", linked.gsub('/', '\\'), project.gsub('/', '\\')]).success?.should be_true

          analyzer = Analyzer::AI::Unified.new(build_ai_options(project))
          started = Time.instant
          result = analyzer.__test_run_agent_tool("grep", %({"pattern":"TOKEN","path":".","file_pattern":"*.py"}))
          (Time.instant - started).should be < 5.seconds
          result.should eq("NO_MATCH")
        ensure
          Process.run("cmd.exe", ["/d", "/c", "rmdir", linked.gsub('/', '\\')])
          FileUtils.rm_rf(project)
        end
      end

      # Two junctions per level. An ancestor check does not stop this: every
      # path is acyclic, and walking each spelling lists the leaf 2^(n-1) times.
      it "greps a directory reached through many junction paths once" do
        project = File.tempname("noir-agent-grep-junction-fanout")
        depth = 18
        links = [] of String
        Dir.mkdir_p(project)
        begin
          (1..depth).each do |level|
            Dir.mkdir_p(File.join(project, "L#{level}"))
            File.write(File.join(project, "L#{level}", "mod.py"), "TOKEN #{level}\n")
          end
          (1...depth).each do |level|
            %w[a b].each do |name|
              link = File.join(project, "L#{level}", name)
              target = File.join(project, "L#{level + 1}")
              Process.run("cmd.exe", ["/d", "/c", "mklink", "/J", link.gsub('/', '\\'), target.gsub('/', '\\')]).success?.should be_true
              links << link
            end
          end

          analyzer = Analyzer::AI::Unified.new(build_ai_options(project))
          started = Time.instant
          result = analyzer.__test_run_agent_tool("grep", %({"pattern":"TOKEN","path":".","file_pattern":"*.py"}))
          (Time.instant - started).should be < 30.seconds
          result.scan(/mod\.py:\d+:/).size.should eq(depth)
        ensure
          links.reverse_each { |link| Process.run("cmd.exe", ["/d", "/c", "rmdir", link.gsub('/', '\\')]) }
          FileUtils.rm_rf(project)
        end
      end
    {% end %}

    it "withholds credentials files from every path that reaches the provider" do
      temp_dir = File.tempname
      Dir.mkdir(temp_dir)
      begin
        Dir.mkdir(File.join(temp_dir, ".ssh"))
        File.write(File.join(temp_dir, ".ssh", "id_rsa"), "TOKEN=leak")
        File.write(File.join(temp_dir, ".env.production"), "TOKEN=leak")
        File.write(File.join(temp_dir, "deploy.pem"), "TOKEN=leak")
        File.write(File.join(temp_dir, "prod.tfvars"), "TOKEN=leak")
        File.write(File.join(temp_dir, "secrets.go"), "TOKEN=route")

        analyzer = Analyzer::AI::Unified.new(build_ai_options(temp_dir))
        {".env", ".env.local", "id_ed25519.pub", "server.KEY", "credentials", "secrets.yml", ".npmrc", "x.tfstate", "serviceAccountKey.json", "gcp-credentials.json", "prod.env", "id_ed25519_sk", ".s3cfg", "AuthKey_AB12.p8", ".kube/config"}.each do |name|
          analyzer.sensitive?("/repo/#{name}").should be_true
        end
        {"secrets.go", "credentials_controller.rb", "environment.ts", "keys.py", "config", ".git/hooks/config"}.each do |name|
          analyzer.sensitive?("/repo/#{name}").should be_false
        end

        analyzer.__test_run_agent_tool("read_file", %({"path":".env.production"})).should_not contain("leak")
        File.symlink(File.join(temp_dir, ".env.production"), File.join(temp_dir, "config.js"))
        analyzer.__test_run_agent_tool("read_file", %({"path":"config.js"})).should_not contain("leak")
        listing = analyzer.__test_run_agent_tool("list_directory", %({"path":"."}))
        listing.should_not contain("id_rsa")
        listing.should_not contain("deploy.pem")
        listing.should contain("secrets.go")
        grep = analyzer.__test_run_agent_tool("grep", %({"pattern":"TOKEN","path":".","file_pattern":"*"}))
        grep.should_not contain("leak")
        grep.should contain("secrets.go")

        options = build_ai_options(temp_dir)
        options["ai_include_sensitive"] = YAML::Any.new(true)
        Analyzer::AI::Unified.new(options).__test_run_agent_tool("read_file", %({"path":"deploy.pem"})).should contain("leak")
      ensure
        FileUtils.rm_rf(temp_dir)
      end
    end

    it "truncates large files in read_file tool" do
      temp_dir = File.tempname
      Dir.mkdir(temp_dir)
      begin
        File.write(File.join(temp_dir, "large.cr"), "A" * 12_000)
        analyzer = Analyzer::AI::Unified.new(build_ai_options(temp_dir))
        result = analyzer.__test_run_agent_tool("read_file", %({"path":"large.cr"}))
        result.should contain("truncated large file")
        result.should contain("---HEAD---")
        result.should contain("---TAIL---")
      ensure
        FileUtils.rm_rf(temp_dir)
      end
    end

    it "returns grep matches for in-scope files" do
      temp_dir = File.tempname
      Dir.mkdir(temp_dir)
      begin
        File.write(File.join(temp_dir, "routes.cr"), "get \"/health\" do\nend\n")
        analyzer = Analyzer::AI::Unified.new(build_ai_options(temp_dir))
        result = analyzer.__test_run_agent_tool("grep", %({"pattern":"health","path":".","file_pattern":"*.cr"}))
        result.should contain("routes.cr:1:")
      ensure
        FileUtils.rm_rf(temp_dir)
      end
    end

    it "caches repeated tool calls for identical inputs" do
      temp_dir = File.tempname
      Dir.mkdir(temp_dir)
      begin
        File.write(File.join(temp_dir, "routes.cr"), "get \"/health\" do\nend\n")
        analyzer = Analyzer::AI::Unified.new(build_ai_options(temp_dir))

        analyzer.__test_agent_tool_cache_size.should eq(0)
        first = analyzer.__test_run_agent_tool("grep", %({"pattern":"health","path":".","file_pattern":"*.cr"}))
        size_after_first = analyzer.__test_agent_tool_cache_size
        second = analyzer.__test_run_agent_tool("grep", %({"pattern":"health","path":".","file_pattern":"*.cr"}))
        size_after_second = analyzer.__test_agent_tool_cache_size

        first.should eq(second)
        size_after_first.should eq(1)
        size_after_second.should eq(size_after_first)
      ensure
        FileUtils.rm_rf(temp_dir)
      end
    end

    it "parses action payload shape" do
      analyzer = Analyzer::AI::Unified.new(build_ai_options("."))
      action = analyzer.__test_parse_agent_action(%({"action":"grep","args":{"pattern":"route"}}))

      action = action.should_not be_nil
      action[:action].should eq("grep")
      action[:args]["pattern"].as_s.should eq("route")
    end

    it "prunes agent context growth by message count and char budget" do
      analyzer = Analyzer::AI::Unified.new(build_ai_options("."))
      messages = [
        {"role" => "system", "content" => "system"},
        {"role" => "user", "content" => "seed"},
      ] of Hash(String, String)

      30.times do |i|
        analyzer.__test_append_agent_message(messages, "assistant", %({"action":"grep","args":{"pattern":"p#{i}"}}))
        analyzer.__test_append_agent_message(messages, "user", "Tool result:\n" + ("x" * 12_000))
      end

      dynamic_limit, char_limit = analyzer.__test_agent_context_limits
      (messages.size - 2).should be <= dynamic_limit
      analyzer.__test_estimate_messages_chars(messages).should be <= char_limit
      messages[0]["role"].should eq("system")
      messages[1]["role"].should eq("user")
    end

    it "compacts oversized tool results before feedback append" do
      analyzer = Analyzer::AI::Unified.new(build_ai_options("."))
      limit = analyzer.__test_agent_tool_result_char_limit
      compacted = analyzer.__test_compact_tool_result("x" * (limit + 4000))

      compacted.should contain("tool result truncated")
      compacted.should contain("---HEAD---")
      compacted.should contain("---TAIL---")
      compacted.size.should be < limit + 512
    end
  end
end
