require "../../spec_helper"
require "file_utils"
require "../../../src/utils/git_snapshot"

module Noir::GitSnapshot
  def snapshot_path_for_spec(tree : String, relative : String) : String?
    snapshot_path(tree, relative)
  end
end

private def git!(dir : String, *args : String) : String
  output = IO::Memory.new
  error = IO::Memory.new
  status = Process.run("git", args: ["-C", dir, "-c", "user.email=spec@noir", "-c", "user.name=spec",
                                     "-c", "commit.gpgsign=false"] + args.to_a,
    output: output, error: error)
  raise "git #{args.join(" ")} failed: #{error}" unless status.success?
  output.to_s
end

private def git_input!(dir : String, input : String, *args : String) : String
  output = IO::Memory.new
  error = IO::Memory.new
  status = Process.run("git", args: ["-C", dir, "-c", "user.email=spec@noir", "-c", "user.name=spec",
                                     "-c", "commit.gpgsign=false"] + args.to_a,
    input: IO::Memory.new(input), output: output, error: error)
  raise "git #{args.join(" ")} failed: #{error}" unless status.success?
  output.to_s.strip
end

# A repository with two commits: `app/` and `lib/` at the first, and a new
# file, a changed file and an untracked file on top.
private def with_repo(&)
  root = File.tempname("noir-git-snapshot-spec-")
  Dir.mkdir_p(File.join(root, "app"))
  Dir.mkdir_p(File.join(root, "lib"))
  File.write(File.join(root, "app", "routes.rb"), "get '/old' do\nend\n")
  File.write(File.join(root, "lib", "helper.rb"), "# helper\n")
  git!(root, "init", "-q")
  git!(root, "add", "-A")
  git!(root, "commit", "-q", "-m", "first")
  File.write(File.join(root, "app", "routes.rb"), "get '/new' do\nend\n")
  File.write(File.join(root, "app", "added.rb"), "post '/added' do\nend\n")
  git!(root, "add", "-A")
  git!(root, "commit", "-q", "-m", "second")
  File.write(File.join(root, "app", "untracked.rb"), "# untracked\n")
  yield root
ensure
  FileUtils.rm_rf(root) if root
end

private def with_snapshot(ref : String, bases : Array(String), &)
  snapshot = Noir::GitSnapshot.materialize(ref, bases)
  begin
    yield snapshot
  ensure
    FileUtils.rm_rf(snapshot.root)
  end
end

describe Noir::GitSnapshot do
  it "writes the files a revision tracked, not the working tree" do
    with_repo do |repo|
      with_snapshot("HEAD~1", [repo]) do |snapshot|
        base = snapshot.bases.first
        File.read(File.join(base, "app", "routes.rb")).should contain("/old")
        File.exists?(File.join(base, "app", "added.rb")).should be_false
        File.exists?(File.join(base, "app", "untracked.rb")).should be_false
        File.exists?(File.join(base, "lib", "helper.rb")).should be_true
        snapshot.commit.should eq(git!(repo, "rev-parse", "HEAD~1").strip)
      end
    end
  end

  it "materializes raw blobs even when attributes require a filter" do
    with_repo do |repo|
      File.write(File.join(repo, ".gitattributes"), "*.rb filter=noir-snapshot-spec\n")
      git!(repo, "add", ".gitattributes")
      git!(repo, "commit", "-q", "-m", "filter attribute")
      # Declare a required filter without configuring an executable driver.
      git!(repo, "config", "filter.noir-snapshot-spec.required", "true")
      with_snapshot("HEAD", [repo]) do |snapshot|
        File.read(File.join(snapshot.bases.first, "app", "routes.rb")).should eq("get '/new' do\nend\n")
      end
    end
  end

  {% unless flag?(:win32) %}
    it "runs no program that the repository configures for fsmonitor or filters" do
      with_repo do |repo|
        markers = File.tempname("noir-git-snapshot-markers-")
        Dir.mkdir(markers)
        begin
          File.write(File.join(repo, ".gitattributes"), "*.rb filter=noir-snapshot-spec\n")
          git!(repo, "add", ".gitattributes")
          git!(repo, "commit", "-q", "-m", "filter attribute")
          # Configured after the commits, so only `materialize` could run them.
          {
            "core.fsmonitor"                    => "false",
            "filter.noir-snapshot-spec.smudge"  => "cat",
            "filter.noir-snapshot-spec.clean"   => "cat",
            "filter.noir-snapshot-spec.process" => "exit 1",
          }.each do |key, tail|
            name = key.split('.').last
            git!(repo, "config", key, "touch '#{File.join(markers, name)}'; #{tail}")
          end
          with_snapshot("HEAD", [repo]) do |snapshot|
            File.read(File.join(snapshot.bases.first, "app", "routes.rb")).should eq("get '/new' do\nend\n")
          end
          Dir.children(markers).should be_empty
        ensure
          FileUtils.rm_rf(markers)
        end
      end
    end
  {% end %}

  it "skips a tree entry the file system cannot hold instead of failing" do
    with_repo do |repo|
      blob = git!(repo, "rev-parse", "HEAD:app/routes.rb").strip
      app = git!(repo, "rev-parse", "HEAD:app").strip
      # A file and a directory with the same name: distinct to git, one name
      # on disk (the same thing a case-insensitive file system does to `A`
      # and `a/`).
      inner = git_input!(repo, "100644 blob #{blob}\tx.rb\n", "mktree")
      top = git_input!(repo, "040000 tree #{app}\tapp\n100644 blob #{blob}\tdup\n040000 tree #{inner}\tdup\n", "mktree")
      commit = git_input!(repo, "", "commit-tree", top, "-m", "colliding names")
      with_snapshot(commit, [repo]) do |snapshot|
        File.read(File.join(snapshot.bases.first, "app", "routes.rb")).should eq("get '/new' do\nend\n")
      end
    end
  end

  it "ignores the user's pathspec environment switches" do
    with_repo do |repo|
      saved = {"GIT_ICASE_PATHSPECS" => ENV["GIT_ICASE_PATHSPECS"]?, "GIT_LITERAL_PATHSPECS" => ENV["GIT_LITERAL_PATHSPECS"]?}
      begin
        {"GIT_ICASE_PATHSPECS", "GIT_LITERAL_PATHSPECS"}.each do |name|
          saved.each_key { |key| ENV.delete(key) }
          ENV[name] = "1"
          with_snapshot("HEAD~1", [File.join(repo, "app")]) do |snapshot|
            File.read(File.join(snapshot.bases.first, "routes.rb")).should eq("get '/old' do\nend\n")
          end
        end
      ensure
        saved.each { |key, value| value ? (ENV[key] = value) : ENV.delete(key) }
      end
    end
  end

  it "explains that a partial clone's missing objects are not fetched" do
    with_repo do |repo|
      git!(repo, "config", "uploadpack.allowFilter", "true")
      clone = File.tempname("noir-git-snapshot-partial-")
      begin
        Process.run("git", ["clone", "-q", "--filter=blob:none", "file://#{repo}", clone]).success?.should be_true
        # The old `app/routes.rb` blob is only in the source repository.
        error = expect_raises(Noir::GitSnapshot::Error) { Noir::GitSnapshot.materialize("HEAD~1", [clone]) }
        error.message.to_s.should contain("partial clone")
      ensure
        FileUtils.rm_rf(clone)
      end
    end
  end

  it "preserves committed line endings regardless of checkout attributes" do
    with_repo do |repo|
      File.write(File.join(repo, ".gitattributes"), "raw.txt text eol=crlf\n")
      File.write(File.join(repo, "raw.txt"), "line one\nline two\n")
      git!(repo, "add", ".gitattributes", "raw.txt")
      git!(repo, "commit", "-q", "-m", "line endings")
      with_snapshot("HEAD", [repo]) do |snapshot|
        File.read(File.join(snapshot.bases.first, "raw.txt")).should eq("line one\nline two\n")
      end
    end
  end

  {% unless flag?(:win32) %}
    it "preserves the executable bit on regular files" do
      with_repo do |repo|
        git!(repo, "update-index", "--chmod=+x", "app/routes.rb")
        git!(repo, "commit", "-q", "-m", "executable file")
        with_snapshot("HEAD", [repo]) do |snapshot|
          File.info(File.join(snapshot.bases.first, "app", "routes.rb")).permissions.owner_execute?.should be_true
          File.info(File.join(snapshot.bases.first, "app", "added.rb")).permissions.owner_execute?.should be_false
        end
      end
    end

    it "skips committed symlinks" do
      with_repo do |repo|
        File.symlink("routes.rb", File.join(repo, "app", "link.rb"))
        git!(repo, "add", "app/link.rb")
        git!(repo, "commit", "-q", "-m", "symlink")
        with_snapshot("HEAD", [repo]) do |snapshot|
          link = File.join(snapshot.bases.first, "app", "link.rb")
          File.symlink?(link).should be_false
          File.exists?(link).should be_false
        end
      end
    end
  {% end %}

  it "skips gitlinks" do
    with_repo do |repo|
      oid = git!(repo, "rev-parse", "HEAD").strip
      git!(repo, "update-index", "--add", "--cacheinfo", "160000,#{oid},sub")
      git!(repo, "commit", "-q", "-m", "gitlink")
      with_snapshot("HEAD", [repo]) do |snapshot|
        File.exists?(File.join(snapshot.bases.first, "sub")).should be_false
      end
    end
  end

  it "copies binary and empty blobs byte for byte" do
    with_repo do |repo|
      bytes = Bytes.new(512 * 1024) { |index| (index % 256).to_u8 }
      File.write(File.join(repo, "binary.dat"), bytes)
      File.write(File.join(repo, "empty.dat"), "")
      git!(repo, "add", "binary.dat", "empty.dat")
      git!(repo, "commit", "-q", "-m", "binary and empty blobs")
      with_snapshot("HEAD", [repo]) do |snapshot|
        File.read(File.join(snapshot.bases.first, "binary.dat")).to_slice.should eq(bytes)
        File.size(File.join(snapshot.bases.first, "empty.dat")).should eq(0)
        File.read(File.join(snapshot.bases.first, "lib", "helper.rb")).should eq("# helper\n")
      end
    end
  end

  it "reports a missing blob in the local object database" do
    with_repo do |repo|
      oid = git!(repo, "rev-parse", "HEAD:app/added.rb").strip
      File.delete(File.join(repo, ".git", "objects", oid[0, 2], oid[2..]))
      expect_raises(Noir::GitSnapshot::Error, /Git blob #{oid} is missing from the local repository/) do
        Noir::GitSnapshot.materialize("HEAD", [repo])
      end
    end
  end

  it "rejects invalid paths before opening a scratch file" do
    tree = File.join(Dir.tempdir, "tree")
    ["", ".", "..", "lib/../file", "lib/./file", "lib//file", "lib/", "/absolute",
     ".git", "lib/.GiT/config", "nul\0byte"].each do |relative|
      Noir::GitSnapshot.snapshot_path_for_spec(tree, relative).should be_nil
    end
    Noir::GitSnapshot.snapshot_path_for_spec(tree, "lib/.gitattributes").should eq(File.join(tree, "lib/.gitattributes"))

    {% if flag?(:win32) %}
      ["lib\\file", "file:stream", "C:\\absolute", "lib/.git./config", "lib/NUL.txt", "AUX"].each do |relative|
        Noir::GitSnapshot.snapshot_path_for_spec(tree, relative).should be_nil
      end
    {% else %}
      Noir::GitSnapshot.snapshot_path_for_spec(tree, "file:with\\punctuation").should eq(File.join(tree, "file:with\\punctuation"))
    {% end %}
  end

  it "lists a base with pathspec punctuation literally" do
    with_repo do |repo|
      literal = File.join(repo, "[a]")
      other = File.join(repo, "a")
      Dir.mkdir(literal)
      Dir.mkdir(other)
      File.write(File.join(literal, "literal.txt"), "literal")
      File.write(File.join(other, "other.txt"), "other")
      git!(repo, "add", "-A")
      git!(repo, "commit", "-q", "-m", "literal base")
      with_snapshot("HEAD", [literal]) do |snapshot|
        File.read(File.join(snapshot.bases.first, "literal.txt")).should eq("literal")
        File.exists?(File.join(snapshot.root, "tree", "a")).should be_false
      end
      with_snapshot("HEAD", [literal, repo]) do |snapshot|
        File.read(File.join(snapshot.bases.last, "a", "other.txt")).should eq("other")
      end
    end
  end

  it "names its checkout with a noir-diff-ref- prefix so a leaked one can be found" do
    with_repo do |repo|
      with_snapshot("HEAD", [repo]) do |snapshot|
        File.basename(snapshot.root).should start_with("noir-diff-ref-")
      end
    end
  end

  it "keeps a leading space in a base directory's name" do
    with_repo do |repo|
      spaced = File.join(repo, " app")
      Dir.mkdir_p(spaced)
      File.write(File.join(spaced, "routes.rb"), "get '/spaced' do\nend\n")
      git!(repo, "add", "-A")
      git!(repo, "commit", "-q", "-m", "spaced")
      with_snapshot("HEAD", [spaced]) do |snapshot|
        base = snapshot.bases.first
        base.should end_with("/ app")
        File.read(File.join(base, "routes.rb")).should contain("/spaced")
      end
    end
  end

  it "maps a base inside the repository to the same place in the snapshot" do
    with_repo do |repo|
      with_snapshot("HEAD~1", [File.join(repo, "app")]) do |snapshot|
        base = snapshot.bases.first
        base.should end_with("/app")
        File.exists?(File.join(base, "routes.rb")).should be_true
        # Only the scanned subtree is written.
        File.exists?(File.join(snapshot.root, "tree", "lib")).should be_false
      end
    end
  end

  it "leaves the repository's HEAD, index and working tree alone" do
    with_repo do |repo|
      head = git!(repo, "rev-parse", "HEAD")
      status = git!(repo, "status", "--porcelain")
      with_snapshot("HEAD~1", [repo]) { }
      git!(repo, "rev-parse", "HEAD").should eq(head)
      git!(repo, "status", "--porcelain").should eq(status)
      File.read(File.join(repo, "app", "routes.rb")).should contain("/new")
    end
  end

  it "works from inside a git hook, which exports GIT_DIR and GIT_INDEX_FILE" do
    with_repo do |repo|
      saved = {"GIT_DIR" => ENV["GIT_DIR"]?, "GIT_INDEX_FILE" => ENV["GIT_INDEX_FILE"]?}
      # What git hands a pre-push hook run from the repository root: both
      # relative, so they break as soon as a call moves into a subdirectory.
      ENV["GIT_DIR"] = ".git"
      ENV["GIT_INDEX_FILE"] = ".git/index"
      begin
        with_snapshot("HEAD~1", [File.join(repo, "app")]) do |snapshot|
          File.read(File.join(snapshot.bases.first, "routes.rb")).should contain("/old")
        end
      ensure
        saved.each { |name, value| value ? (ENV[name] = value) : ENV.delete(name) }
      end
    end
  end

  it "scans a base that did not exist at the revision as an empty directory" do
    with_repo do |repo|
      fresh = File.join(repo, "fresh")
      Dir.mkdir(fresh)
      with_snapshot("HEAD", [fresh]) do |snapshot|
        Dir.exists?(snapshot.bases.first).should be_true
        Dir.children(snapshot.bases.first).should be_empty
      end
    end
  end

  it "rejects a revision that does not exist" do
    with_repo do |repo|
      expect_raises(Noir::GitSnapshot::Error, /does not name a commit/) do
        Noir::GitSnapshot.materialize("no-such-branch", [repo])
      end
    end
  end

  it "rejects a revision that git would read as an option" do
    with_repo do |repo|
      expect_raises(Noir::GitSnapshot::Error, /not an option/) do
        Noir::GitSnapshot.materialize("--output=/tmp/x", [repo])
      end
    end
  end

  it "rejects a base outside any repository" do
    dir = File.tempname("noir-git-snapshot-nogit-")
    Dir.mkdir(dir)
    begin
      expect_raises(Noir::GitSnapshot::Error, /inside a git repository/) do
        Noir::GitSnapshot.materialize("HEAD", [dir])
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "rejects bases spread over two repositories" do
    with_repo do |first|
      with_repo do |second|
        expect_raises(Noir::GitSnapshot::Error, /one git repository/) do
          Noir::GitSnapshot.materialize("HEAD", [first, second])
        end
      end
    end
  end

  it "relocates code paths from the snapshot back to the user's base" do
    snapshot = Noir::GitSnapshot::Snapshot.new(root: "/tmp/snap", commit: "abc",
      bases: ["/tmp/snap/tree/app", "/tmp/snap/tree/app2"])
    endpoints = [
      Endpoint.new("/a", "GET", Details.new(PathInfo.new("/tmp/snap/tree/app/routes.rb", 3))),
      Endpoint.new("/b", "GET", Details.new(PathInfo.new("/tmp/snap/tree/app2/x.rb", 1))),
      Endpoint.new("/c", "GET", Details.new(PathInfo.new("/elsewhere/y.rb", 1))),
    ]

    relocated = snapshot.relocate(endpoints, ["./app", "./app2"])

    relocated.map(&.details.code_paths.first.path).should eq(["./app/routes.rb", "./app2/x.rb", "/elsewhere/y.rb"])
    relocated.first.details.code_paths.first.line.should eq(3)
  end

  it "relocates callee, tag and AI-context paths as well" do
    snapshot = Noir::GitSnapshot::Snapshot.new(root: "/tmp/snap", commit: "abc", bases: ["/tmp/snap/tree/app"])
    endpoint = Endpoint.new("/a", "GET")
    endpoint.handler = Handler.new("handle", "/tmp/snap/tree/app/handlers.rb", 12)
    endpoint.handler.not_nil!.dispatch_path = "/tmp/snap/tree/app/controller.rb"
    endpoint.handler.not_nil!.other_locations = [
      Handler::Location.new("alternate", "/tmp/snap/tree/app/alternate.rb", 7, "/tmp/snap/tree/app/alternate_controller.rb"),
    ]
    endpoint.push_callee(Callee.new("User.find", "/tmp/snap/tree/app/models/user.rb", 7))
    endpoint.push_callee(Callee.new("helper"))
    context = AIContext.new
    context.sinks << AIContextEntry.new("sink", "exec", path: "/tmp/snap/tree/app/run.rb", line: 2)
    endpoint.ai_context = context

    clause = Access::Clause.new([Access::Atom.new(:role, "ADMIN")], "hasRole('ADMIN')", "/tmp/snap/tree/app/a.rb", 4)
    endpoint.tags << Tag.new("auth", "d", "spring_auth", "/tmp/snap/tree/app/a.rb", 4, [clause])

    relocated = snapshot.relocate([endpoint], ["app"]).first

    relocated.tags.first.path.should eq("app/a.rb")
    relocated.tags.first.requires.not_nil!.first.path.should eq("app/a.rb")
    relocated.callees.map(&.path).should eq(["app/models/user.rb", nil])
    relocated.ai_context.not_nil!.sinks.first.path.should eq("app/run.rb")
    relocated.handler.not_nil!.path.should eq("app/handlers.rb")
    relocated.handler.not_nil!.dispatch_path.should eq("app/controller.rb")
    relocated.handler.not_nil!.other_locations.should eq([
      Handler::Location.new("alternate", "app/alternate.rb", 7, "app/alternate_controller.rb"),
    ])
    endpoint.handler.not_nil!.path.should eq("/tmp/snap/tree/app/handlers.rb")
  end
end

describe "git snapshot service evidence" do
  it "relocates all service call evidence without changing external paths" do
    endpoint = Endpoint.new("/start", "GET")
    target = ServiceEndpoint.new("orders", "GET", "/orders")
    sink = AIContextEntry.new("outbound_http", "fetch", path: "/snapshot/tree/web/app.js", line: 10)
    edge = ServiceEdge.new(target, "path_exact", "/snapshot/tree/web/app.js", 10)
    endpoint.calls << ServiceCall.new(sink, "/orders", "GET", [edge])
    endpoint.called_by << edge
    endpoint.called_by << ServiceEdge.new(target, "path_exact", "/external/helper.js", 11)
    snapshot = Noir::GitSnapshot::Snapshot.new("/snapshot", "HEAD", ["/snapshot/tree"])
    relocated = snapshot.relocate([endpoint], ["/repo"]).first
    relocated.calls.first.sink.path.should eq("/repo/web/app.js")
    relocated.calls.first.matches.first.path.should eq("/repo/web/app.js")
    relocated.called_by.first.path.should eq("/repo/web/app.js")
    relocated.called_by.last.path.should eq("/external/helper.js")
    relocated.calls.first.matches.first.endpoint.url.should eq("/orders")
  end

  it "materializes baseline CODEOWNERS at snapshot.tree for nested scan roots when requested" do
    with_repo do |repo|
      Dir.mkdir_p(File.join(repo, ".github"))
      File.write(File.join(repo, ".github", "CODEOWNERS"), "/app/ @org/app-baseline\n")
      git!(repo, "add", ".github/CODEOWNERS")
      git!(repo, "commit", "-q", "-m", "add codeowners")
      File.write(File.join(repo, ".github", "CODEOWNERS"), "/app/ @org/app-current\n")
      git!(repo, "commit", "-q", "-am", "update codeowners")

      nested = File.join(repo, "app")
      without = Noir::GitSnapshot.materialize("HEAD~1", [nested])
      begin
        File.exists?(File.join(without.tree, ".github", "CODEOWNERS")).should be_false
      ensure
        FileUtils.rm_rf(without.root)
      end

      snapshot = Noir::GitSnapshot.materialize("HEAD~1", [nested], include_codeowners: true)
      begin
        File.read(File.join(snapshot.tree, ".github", "CODEOWNERS")).should eq("/app/ @org/app-baseline\n")
        File.exists?(File.join(snapshot.bases.first, "routes.rb")).should be_true
        File.exists?(File.join(snapshot.tree, "lib", "helper.rb")).should be_false
      ensure
        FileUtils.rm_rf(snapshot.root)
      end
    end
  end

  it "suppresses lower-precedence CODEOWNERS when a higher-precedence candidate is a tracked symlink" do
    with_repo do |repo|
      File.write(File.join(repo, "CODEOWNERS"), "* @org/root\n")
      Dir.mkdir_p(File.join(repo, "docs"))
      File.write(File.join(repo, "docs", "CODEOWNERS"), "* @org/docs\n")
      git!(repo, "add", "CODEOWNERS", "docs/CODEOWNERS")

      # Stage a tracked `.github/CODEOWNERS` symlink via index mode 120000 so
      # the test works identically on platforms without OS symlink privileges.
      target_blob = File.join(repo, "target.txt")
      File.write(target_blob, "../CODEOWNERS")
      link_oid = git!(repo, "hash-object", "-w", target_blob).strip
      File.delete(target_blob)
      git!(repo, "update-index", "--add", "--cacheinfo", "120000,#{link_oid},.github/CODEOWNERS")
      git!(repo, "commit", "-q", "-m", "symlinked github codeowners")

      nested = File.join(repo, "app")
      [nested, repo].each do |base|
        snapshot = Noir::GitSnapshot.materialize("HEAD", [base], include_codeowners: true)
        begin
          github_link = File.join(snapshot.tree, ".github", "CODEOWNERS")
          File.symlink?(github_link).should be_false
          File.exists?(github_link).should be_false
          File.exists?(File.join(snapshot.tree, "CODEOWNERS")).should be_false
          File.exists?(File.join(snapshot.tree, "docs", "CODEOWNERS")).should be_false
        ensure
          FileUtils.rm_rf(snapshot.root)
        end
      end
    end
  end

  it "keeps root CODEOWNERS when .github itself is a tracked symlink directory" do
    with_repo do |repo|
      Dir.mkdir_p(File.join(repo, "config"))
      File.write(File.join(repo, "config", "CODEOWNERS"), "* @org/config\n")
      File.write(File.join(repo, "CODEOWNERS"), "* @org/root\n")
      git!(repo, "add", "config/CODEOWNERS", "CODEOWNERS")

      target_blob = File.join(repo, "target.txt")
      File.write(target_blob, "config")
      link_oid = git!(repo, "hash-object", "-w", target_blob).strip
      File.delete(target_blob)
      git!(repo, "update-index", "--add", "--cacheinfo", "120000,#{link_oid},.github")
      git!(repo, "commit", "-q", "-m", "symlinked github dir")

      snapshot = Noir::GitSnapshot.materialize("HEAD", [File.join(repo, "app")], include_codeowners: true)
      begin
        File.exists?(File.join(snapshot.tree, ".github")).should be_false
        File.read(File.join(snapshot.tree, "CODEOWNERS")).should eq("* @org/root\n")
      ensure
        FileUtils.rm_rf(snapshot.root)
      end
    end
  end
end
