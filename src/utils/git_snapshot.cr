require "file_utils"
require "../models/endpoint"
require "../models/logger"
require "./git_executable"

module Noir
  # Materializes the files a git revision tracked into a scratch directory,
  # so `--diff-ref REF` can scan the old side of a diff without the user
  # checking it out first.
  #
  # List the tree and stream raw blobs into scratch files. The scanned
  # repository controls its Git config and attributes, so avoid index
  # operations and checkout conversions that can run its programs.
  # Git reads local objects only and leaves HEAD, the index and worktree alone.
  module GitSnapshot
    class Error < Exception
    end

    # `root` is the scratch directory to delete when the scan is done;
    # `bases[i]` is where the old side of `base_paths[i]` lives inside it.
    record Snapshot, root : String, commit : String, bases : Array(String) do
      # Repository root directory inside the materialized scratch checkout.
      def tree : String
        File.join(root, "tree")
      end

      # Rewrites every code path under `bases[i]` to sit under
      # `originals[i]` instead, so endpoints scanned out of the scratch
      # checkout name the file where the user would look for it.
      def relocate(endpoints : Array(Endpoint), originals : Array(String)) : Array(Endpoint)
        pairs = bases.zip(originals).sort_by! { |pair| -pair[0].size }
        endpoints.map do |endpoint|
          details = endpoint.details
          details.code_paths = details.code_paths.map do |info|
            PathInfo.new(relocate_path(info.path, pairs), info.line)
          end
          endpoint.details = details
          # `--include callee` and `--ai-context` carry file paths of their
          # own, read out of the same scratch checkout.
          endpoint.callees = endpoint.callees.map do |callee|
            callee.path = callee.path.try { |path| relocate_path(path, pairs) }
            callee
          end
          if handler = endpoint.handler
            relocate = ->(path : String?) { path.try { |value| relocate_path(value, pairs) } }
            relocated = Handler.new(handler.name, relocate.call(handler.path), handler.line)
            relocated.dispatch_path = relocate.call(handler.dispatch_path)
            if locations = handler.other_locations
              relocated.other_locations = locations.map do |location|
                Handler::Location.new(location.name, relocate.call(location.path), location.line, relocate.call(location.dispatch_path))
              end
            end
            endpoint.handler = relocated
          end
          if context = endpoint.ai_context
            endpoint.ai_context = relocate_context(context, pairs)
          end
          endpoint.calls = endpoint.calls.map do |call|
            sink = call.sink
            sink.path = sink.path.try { |path| relocate_path(path, pairs) }
            ServiceCall.new(sink, call.url, call.method, call.matches.map { |edge| relocate_edge(edge, pairs) })
          end
          endpoint.called_by = endpoint.called_by.map { |edge| relocate_edge(edge, pairs) }
          # A diff names where a lost guard was declared on the old side.
          endpoint.tags = endpoint.tags.map do |tag|
            tag.path = tag.path.try { |path| relocate_path(path, pairs) }
            tag.requires = tag.requires.try &.map do |clause|
              Access::Clause.new(clause.any_of, clause.source, clause.path.try { |path| relocate_path(path, pairs) }, clause.line)
            end
            tag
          end
          endpoint
        end
      end

      private def relocate_edge(edge : ServiceEdge, pairs : Array({String, String})) : ServiceEdge
        path = edge.path.try { |value| relocate_path(value, pairs) }
        ServiceEdge.new(edge.endpoint, edge.matched_by, path, edge.line)
      end

      private def relocate_context(context : AIContext, pairs : Array({String, String})) : AIContext
        relocate = ->(entries : Array(AIContextEntry)) do
          entries.map do |entry|
            entry.path = entry.path.try { |path| relocate_path(path, pairs) }
            entry
          end
        end
        context.guards = relocate.call(context.guards)
        context.callees = relocate.call(context.callees)
        context.sources = relocate.call(context.sources)
        context.sinks = relocate.call(context.sinks)
        context.validators = relocate.call(context.validators)
        context.signals = relocate.call(context.signals)
        context
      end

      private def relocate_path(path : String, pairs : Array({String, String})) : String
        pairs.each do |(from, to)|
          return to if path == from
          return File.join(to, path[from.size + 1..]) if path.starts_with?(from) && path[from.size]? == '/'
        end
        path
      end
    end

    extend self

    # Variables that tell git *which* repository and index to use. Git
    # exports them to the hooks it runs, and a pre-push hook is a natural
    # place for `noir scan --diff-ref origin/main --fail-on ...` — but there
    # `GIT_DIR` is typically the relative `.git`, which stops resolving the
    # moment `-C` moves into a subdirectory. Each call names its repository
    # with `-C`, so these are cleared for it.
    # `GIT_CONFIG_PARAMETERS`/`GIT_CONFIG_COUNT` (the `-c` channel) are kept.
    # Our explicit overrides take precedence for the settings below.
    # The `GIT_*_PATHSPECS` switches change how our `:(literal)` pathspecs
    # parse: `GIT_LITERAL_PATHSPECS` reads the magic as part of the name (an
    # empty old side, every endpoint "added"), and `ls-tree` rejects
    # `GIT_ICASE_PATHSPECS` outright.
    REPOSITORY_ENV = %w[
      GIT_DIR GIT_WORK_TREE GIT_IMPLICIT_WORK_TREE GIT_COMMON_DIR GIT_PREFIX
      GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
      GIT_SHALLOW_FILE GIT_GRAFT_FILE
      GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS
    ]

    private GIT_OPTIONS = [
      "--no-pager",
      "-c", "core.fsmonitor=false",
      "-c", "core.hooksPath=#{File::NULL}",
      "-c", "protocol.allow=never",
    ]

    private CODEOWNERS_PATHS = [
      ".github/CODEOWNERS",
      "CODEOWNERS",
      "docs/CODEOWNERS",
    ]

    private record TreeBlob, oid : String, path : String, executable : Bool

    def materialize(ref : String, base_paths : Array(String), *, logger : NoirLogger? = nil, include_codeowners : Bool = false) : Snapshot
      raise Error.new("--diff-ref needs a git revision, got an empty value") if ref.empty?
      # Every call below passes `ref` as an argument, and git reads a leading
      # dash as an option there, not as a revision name.
      raise Error.new("--diff-ref must name a git revision, not an option: #{ref}") if ref.starts_with?('-')

      toplevel = repository_root(base_paths)
      commit = resolve_commit(toplevel, ref)
      relatives = base_paths.map { |base| relative_to_root(base, toplevel) }

      # Prefix, not suffix (the one-arg form), so a signal-killed run's leftover
      # is still findable as `noir-diff-ref-*`.
      root = File.tempname("noir-diff-ref", nil)
      Dir.mkdir(root, 0o700)
      begin
        tree = File.join(root, "tree")
        Dir.mkdir(tree)
        entries = list_blobs(toplevel, commit, relatives, tree, logger, include_codeowners: include_codeowners)
        write_blobs(toplevel, commit, entries, logger) unless entries.empty?
        bases = relatives.map_with_index do |relative, index|
          path = relative.empty? ? tree : snapshot_path(tree, relative)
          raise Error.new("--diff-ref base path is outside the repository #{toplevel}: #{base_paths[index]}") unless path
          # A base that did not exist at REF is a real answer — everything
          # under it is new — so it scans as an empty directory rather than
          # failing the run.
          Dir.mkdir_p(path) unless File.exists?(path)
          path
        end
        Snapshot.new(root: root, commit: commit, bases: bases)
      rescue e
        FileUtils.rm_rf(root)
        raise e
      end
    end

    # Every base has to sit in one repository: REF names a commit of a
    # specific repository, and two roots would make it ambiguous which.
    private def repository_root(base_paths : Array(String)) : String
      roots = base_paths.map do |base|
        dir = File.directory?(base) ? base : File.dirname(base)
        result = git(["-C", dir, "rev-parse", "--show-toplevel"])
        unless result[:ok]
          raise Error.new("--diff-ref needs the scan path to be inside a git repository: #{base}#{detail(result[:error])}")
        end
        result[:output].strip
      end.uniq!

      if roots.size > 1
        raise Error.new("--diff-ref needs every base path inside one git repository, found #{roots.size}: #{roots.join(", ")}")
      end
      roots.first
    end

    private def resolve_commit(toplevel : String, ref : String) : String
      result = git(["-C", toplevel, "rev-parse", "--verify", "--quiet", "#{ref}^{commit}"])
      return result[:output].strip if result[:ok]

      message = "--diff-ref #{ref} does not name a commit in #{toplevel}"
      if git(["-C", toplevel, "rev-parse", "--is-shallow-repository"])[:output].strip == "true"
        # The default `actions/checkout` is a depth-1 clone, which is where
        # this is hit first. Say so instead of leaving a bare "unknown ref".
        message += " (this is a shallow clone; fetch the revision first, e.g. `git fetch origin #{ref}` or actions/checkout with `fetch-depth: 0`)"
      end
      raise Error.new(message)
    end

    # The path of `base` relative to the repository root, "" for the root
    # itself. Asked of git (`--show-prefix`) rather than worked out by
    # comparing paths: the spelled base and git's reported root can name the
    # same directory differently — `/tmp` vs `/private/tmp` on macOS, an 8.3
    # short name (`RUNNER~1`) vs the long one on Windows — and git already
    # resolves both the way it resolved the root.
    private def relative_to_root(base : String, toplevel : String) : String
      dir = File.directory?(base) ? base : File.dirname(base)
      result = git(["-C", dir, "rev-parse", "--show-prefix"])
      unless result[:ok]
        raise Error.new("--diff-ref base path is outside the repository #{toplevel}: #{base}#{detail(result[:error])}")
      end
      # Only git's line ending: a base directory may legitimately start or end
      # with a space.
      prefix = result[:output].chomp.chomp('/')
      return prefix if dir == base
      prefix.empty? ? File.basename(base) : "#{prefix}/#{File.basename(base)}"
    end

    private def list_blobs(toplevel : String, commit : String, relatives : Array(String),
                           tree : String, logger : NoirLogger?, *, include_codeowners : Bool = false) : Array(TreeBlob)
      args = ["-C", toplevel, "ls-tree", "-r", "-z", "--full-tree", commit, "--"]
      # A root base needs the entire tree. Otherwise use literal pathspecs so
      # a base named `*` or `[a]` selects only that name. When CODEOWNERS
      # lookup is requested on a nested base, also materialize the repo-root
      # CODEOWNERS candidate files from the baseline commit.
      unless relatives.any?(&.empty?)
        pathspecs = relatives.map { |relative| ":(literal)#{relative}" }
        if include_codeowners
          CODEOWNERS_PATHS.each { |path| pathspecs << ":(literal)#{path}" }
        end
        args.concat(pathspecs)
      end
      listed = git(args)
      raise Error.new("could not read the tree of #{commit}#{detail(listed[:error])}#{partial_clone_hint(toplevel)}") unless listed[:ok]

      entries = [] of TreeBlob
      seen_paths = Set(String).new
      regular_codeowners = Set(String).new
      symlinked_codeowners = Set(String).new
      rejected = 0
      IO::Memory.new(listed[:output]).each_line('\0', chomp: true) do |record|
        metadata, separator, relative = record.partition('\t')
        fields = metadata.split(' ')
        if separator.empty? || fields.size != 3
          raise Error.new("could not list the files of #{commit}: invalid git ls-tree record")
        end
        mode, _, oid = fields
        path = snapshot_path(tree, relative)
        unless path
          rejected += 1
          next
        end
        if include_codeowners && mode == "120000" && CODEOWNERS_PATHS.includes?(relative)
          symlinked_codeowners << relative
          next
        end
        # A link could lead the scan outside scratch. Skip it entirely so its
        # target name also cannot be mistaken for source text. Gitlinks do not
        # carry the contents of the submodule.
        next unless mode.in?("100644", "100755")
        next unless seen_paths.add?(path)
        regular_codeowners << relative if include_codeowners && CODEOWNERS_PATHS.includes?(relative)
        entries << TreeBlob.new(oid, path, mode == "100755")
      end
      if include_codeowners && !symlinked_codeowners.empty?
        blocked = blocked_codeowners_paths(tree, regular_codeowners, symlinked_codeowners)
        entries.reject! { |entry| blocked.includes?(entry.path) } unless blocked.empty?
      end
      logger.try &.debug("Skipped #{rejected} invalid Git tree paths while materializing #{commit}.") if rejected > 0
      entries
    end

    # Preserves GitHub CODEOWNERS precedence without recreating symlinks in the
    # scratch checkout: when a higher-precedence candidate is a tracked symlink,
    # omit lower-precedence candidates so lookup stops instead of falling back.
    private def blocked_codeowners_paths(
      tree : String,
      regular_codeowners : Set(String),
      symlinked_codeowners : Set(String),
    ) : Set(String)
      blocked = Set(String).new
      CODEOWNERS_PATHS.each_with_index do |candidate, index|
        break if regular_codeowners.includes?(candidate)
        next unless symlinked_codeowners.includes?(candidate)

        CODEOWNERS_PATHS[(index + 1)..].each do |lower|
          if lower_path = snapshot_path(tree, lower)
            blocked << lower_path
          end
        end
        break
      end
      blocked
    end

    private def snapshot_path(tree : String, relative : String) : String?
      return if relative.includes?('\0') || Path.new(relative).absolute?
      {% if flag?(:win32) %}
        return unless relative.valid_encoding?
      {% end %}
      relative.split('/').each do |component|
        return if component.in?("", ".", "..") || component.compare(".git", case_insensitive: true).zero?
        {% if flag?(:win32) %}
          # Win32 can interpret these components as separators, streams,
          # aliases for other names, or devices instead of regular files.
          return if component.matches?(/[\\:\x01-\x1f<>"|?*]|[. ]\z/)
          device = component.partition('.').first.rstrip
          return if device.matches?(/\A(?:CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³]|CONIN\$|CONOUT\$)\z/i)
        {% end %}
      end
      path = File.join(tree, relative)
      path if File.expand_path(path).starts_with?(File.join(File.expand_path(tree), ""))
    end

    private def write_blobs(toplevel : String, commit : String, entries : Array(TreeBlob),
                            logger : NoirLogger?) : Nil
      error = IO::Memory.new
      process = begin
        Process.new(git_executable, args: GIT_OPTIONS + ["-C", toplevel, "cat-file", "--batch"], env: git_env,
          input: Process::Redirect::Pipe, output: Process::Redirect::Pipe, error: error)
      rescue e : File::NotFoundError | IO::Error
        raise Error.new("--diff-ref needs git on PATH (#{e.message})")
      end

      # Git can fill stdout while we're still sending requests. The writer
      # closes stdin before reporting back so Git can reach EOF and exit.
      sent = Channel(Exception?).new(1)
      spawn do
        failure = begin
          begin
            entries.each { |entry| process.input.puts(entry.oid) }
          ensure
            process.input.close
          end
          nil
        rescue ex
          ex
        end
        sent.send(failure)
      end

      skipped = 0
      begin
        entries.each { |entry| skipped += 1 unless write_blob(process.output, entry) }
        raise IO::Error.new("unexpected data after the last Git blob") if process.output.read_byte
      ensure
        # On a read or write failure, close stdout first so Git cannot stay
        # blocked writing a response while the request fiber waits on stdin.
        process.output.close
        writer_error = sent.receive
        status = process.wait
      end
      raise Error.new("could not write the files of #{commit}#{detail(error.to_s)}") unless status.success?
      raise Error.new("could not write the files of #{commit}: #{writer_error.message}") if writer_error
      logger.try &.debug("Skipped #{skipped} Git tree entries that this file system could not hold while materializing #{commit}.") if skipped > 0
    rescue err : IO::Error
      raise Error.new("could not write the files of #{commit}: #{err.message}#{detail(error.to_s)}#{partial_clone_hint(toplevel)}")
    end

    # False when the entry was skipped because the file system cannot hold it.
    private def write_blob(output : IO, entry : TreeBlob) : Bool
      header = output.gets(128)
      if header == "#{entry.oid} missing\n"
        raise IO::Error.new("Git blob #{entry.oid} is missing from the local repository")
      end
      unless header && header.ends_with?('\n')
        raise IO::Error.new("incomplete git cat-file header for #{entry.oid}")
      end
      fields = header.chomp.split(' ', limit: 3)
      size = fields[2]?.try(&.to_i64?(whitespace: false))
      unless fields[0]? == entry.oid && fields[1]? == "blob" && size && size >= 0
        raise IO::Error.new("invalid git cat-file blob header for #{entry.oid}")
      end

      # The tree starts empty inside our private directory and we create only
      # directories and regular files, so no intermediate symlink can
      # redirect a write outside the validated path.
      file = begin
        Dir.mkdir_p(File.dirname(entry.path))
        File.new(entry.path, "w", perm: entry.executable ? 0o755 : 0o644)
      rescue File::Error
        # Two tree names that are distinct to git can be one name here: a
        # case-insensitive or normalizing file system folds `A` and `a/`,
        # and a crafted tree can hold a file and a directory of the same
        # name. Skip the entry, as checkout-index did, instead of failing
        # the whole snapshot. Its payload still has to be consumed.
        nil
      end
      # Only the header is a line. The payload can contain any byte.
      copied = file ? IO.copy(output, file, size) : (output.skip(size); size)
      unless copied == size && output.read_byte == 0x0a
        raise IO::Error.new("incomplete git cat-file payload for #{entry.oid}")
      end
      !file.nil?
    ensure
      file.try &.close
    end

    private def git(args : Array(String))
      output = IO::Memory.new
      error = IO::Memory.new
      status = Process.run(git_executable, args: GIT_OPTIONS + args, env: git_env, output: output, error: error)
      {ok: status.success?, output: output.to_s, error: error.to_s}
    rescue e : File::NotFoundError | IO::Error
      raise Error.new("--diff-ref needs git on PATH (#{e.message})")
    end

    private def git_executable : String
      Noir::GitExecutable.path || raise Error.new("--diff-ref needs git on PATH (no git executable in an absolute PATH directory)")
    end

    # Noir never fetches missing objects (see `git_env`), so a blobless or
    # treeless clone fails here. Say why; reading config runs nothing.
    private def partial_clone_hint(toplevel : String) : String
      # Current git marks a partial clone with `remote.<name>.promisor`;
      # older ones set `extensions.partialClone`.
      result = git(["-C", toplevel, "config", "--get-regexp", "^(remote\\..*\\.promisor|extensions\\.partialclone)$"])
      return "" if !result[:ok] || result[:output].strip.empty?
      " (this is a partial clone and Noir does not fetch missing objects; fetch them first, e.g. `git backfill`, or use a clone without --filter)"
    rescue Error
      ""
    end

    private def git_env : Hash(String, String?)
      full_env = {} of String => String?
      REPOSITORY_ENV.each { |name| full_env[name] = nil }
      full_env["GIT_NO_LAZY_FETCH"] = "1"
      # Older Git may attempt a lazy fetch. The empty allowlist also blocks
      # protocols enabled by the repository's protocol.<name>.allow settings.
      full_env["GIT_ALLOW_PROTOCOL"] = ""
      full_env
    end

    private def detail(stderr : String) : String
      line = stderr.lines.map(&.strip).reject(&.empty?).first?
      line ? ": #{line}" : ""
    end
  end
end
